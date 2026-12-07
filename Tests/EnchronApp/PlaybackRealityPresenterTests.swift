import AVFoundation
@testable import Playback
import RealityKit
import simd
import XCTest
@testable import Enchron

nonisolated final class PlaybackRealityPresenterTests: XCTestCase {
    @MainActor
    private func configuredWindowEntity(
        renderer: AVSampleBufferVideoRenderer = AVSampleBufferVideoRenderer(),
        presentation: PlaybackPresentation = .window,
        requestsSpatialVideoMode: Bool = false
    ) -> (Entity, AVSampleBufferVideoRenderer) {
        let entity = Entity()
        PlaybackRealityPresenter.configure(entity, renderer: renderer, presentation: presentation, requestsSpatialVideoMode: requestsSpatialVideoMode)
        return (entity, renderer)
    }

    @MainActor
    private func installWindowSurface(
        verticalFill: Float = 1,
        occlusion: PlaybackWindowChromeOcclusion = .none,
        on videoEntity: Entity = Entity()
    ) throws -> (Entity, CollisionComponent.ShapeResource) {
        let surface = PlaybackVideoEntityStore().windowInteractionSurface
        PlaybackWindowInteractionSurface.install(surface, on: videoEntity, screenSize: [2.4, 1], verticalFill: verticalFill, occlusion: occlusion)
        let collision = try XCTUnwrap(surface.components[CollisionComponent.self])
        return (surface, try XCTUnwrap(collision.shapes.first))
    }

    @MainActor
    func testDockingWorldCanLoadFromProductResources() async throws {
        let scene = try XCTUnwrap(EnvironmentSceneMapping.scene(for: .ocean))
        let world = try await scene.load()
        let restPose = try XCTUnwrap(scene.restPose)
        XCTAssertFalse(world.name.isEmpty)
        XCTAssertGreaterThan(restPose.halfWidth, restPose.halfHeight)
        XCTAssertGreaterThan(restPose.distance, 1)
        XCTAssertGreaterThan(simd_dot(restPose.normal, -restPose.center), 0)
        XCTAssertEqual(simd_length(restPose.normal), 1, accuracy: 0.001)
        XCTAssertEqual(simd_dot(restPose.normal, restPose.up), 0, accuracy: 0.001)
        XCTAssertEqual(simd_dot(restPose.normal, restPose.right), 0, accuracy: 0.001)
    }

    @MainActor
    func testQuietRoomDockingRegionIsTheAuthoredRestPose() async throws {
        let scene = try XCTUnwrap(EnvironmentSceneMapping.scene(for: .quietRoom))
        _ = try await scene.load()
        let restPose = try XCTUnwrap(scene.restPose)
        XCTAssertEqual(restPose.screenHeight, 8, accuracy: 0.01)
        XCTAssertEqual(restPose.screenWidth, 14.23, accuracy: 0.01)
        XCTAssertEqual(restPose.bottomHeight, -0.5, accuracy: 0.01)
        XCTAssertEqual(restPose.distance, 7.98, accuracy: 0.01)
    }

    @MainActor
    func testQuietRoomIgnoresTheRequestedEffectAndAlwaysReturnsLightBrightness() async throws {
        let scene = try XCTUnwrap(EnvironmentSceneMapping.scene(for: .quietRoom))
        let world = try await scene.load()
        XCTAssertEqual(EnvironmentSceneAppearanceApplier.apply(environment: .quietRoom, effect: .dark, scene: scene, to: world), 1)
    }

    @MainActor
    func testWindowBindsTheActiveRendererToVideoPlayerComponent() throws {
        let (entity, renderer) = configuredWindowEntity()
        XCTAssertTrue(PlaybackRealityPresenter.isBound(entity, to: renderer, presentation: .window))
        XCTAssertNil(entity.components[ModelComponent.self])
        let component = try XCTUnwrap(entity.components[VideoPlayerComponent.self])
        XCTAssertTrue(component.videoRenderer === renderer)
        XCTAssertEqual(component.desiredImmersiveViewingMode, .portal)
        XCTAssertEqual(component.desiredSpatialVideoMode, .screen)
    }

    @MainActor
    func testRepeatedWindowConfigurationReusesTheExistingVideoPlayerComponent() throws {
        let (entity, renderer) = configuredWindowEntity()
        var firstComponent = try XCTUnwrap(entity.components[VideoPlayerComponent.self])
        firstComponent.desiredViewingMode = .stereo
        entity.components.set(firstComponent)
        PlaybackRealityPresenter.configure(entity, renderer: renderer, presentation: .window, requestsSpatialVideoMode: true)
        let component = try XCTUnwrap(entity.components[VideoPlayerComponent.self])
        XCTAssertTrue(component.videoRenderer === firstComponent.videoRenderer)
        XCTAssertTrue(component.videoRenderer === renderer)
        XCTAssertEqual(component.desiredViewingMode, .stereo)
        XCTAssertEqual(component.desiredImmersiveViewingMode, .portal)
        XCTAssertEqual(component.desiredSpatialVideoMode, .spatial)
    }

    @MainActor
    func testWindowSourceRequestsProgressiveOnItsExistingRendererBinding() throws {
        let (entity, renderer) = configuredWindowEntity()
        PlaybackRealityPresenter.configure(entity, renderer: renderer, presentation: .window, requestsSpatialVideoMode: false, requestsProgressiveImmersiveViewingMode: true)
        let component = try XCTUnwrap(entity.components[VideoPlayerComponent.self])
        XCTAssertTrue(component.videoRenderer === renderer)
        XCTAssertEqual(component.desiredImmersiveViewingMode, .progressive)
    }

    @MainActor
    func testReapplyingDesiredModesAfterSceneActivationKeepsTheExistingRendererBinding() throws {
        let (entity, renderer) = configuredWindowEntity()
        var configuredComponent = try XCTUnwrap(entity.components[VideoPlayerComponent.self])
        configuredComponent.desiredViewingMode = .stereo
        entity.components.set(configuredComponent)
        PlaybackRealityPresenter.reapplyDesiredModesAfterSceneActivation(entity, presentation: .panorama, requestsSpatialVideoMode: true)
        let component = try XCTUnwrap(entity.components[VideoPlayerComponent.self])
        XCTAssertTrue(component.videoRenderer === renderer)
        XCTAssertEqual(component.desiredViewingMode, .stereo)
        XCTAssertEqual(component.desiredImmersiveViewingMode, .progressive)
        XCTAssertEqual(component.desiredSpatialVideoMode, .spatial)
    }

    @MainActor
    func testCrossRealityViewHandoffKeepsDepartingEntityUntilSceneDisappears() throws {
        let renderer = AVSampleBufferVideoRenderer(), spatialRenderer = AVSampleBufferVideoRenderer()
        let store = PlaybackVideoEntityStore()
        let windowEntity = store.entity(for: renderer, presentation: .window)
        PlaybackRealityPresenter.configure(windowEntity, renderer: renderer, presentation: .window, requestsSpatialVideoMode: false)
        let spatialEntity = store.entity(for: spatialRenderer, presentation: .docked)
        PlaybackRealityPresenter.configure(spatialEntity, renderer: spatialRenderer, presentation: .docked, requestsSpatialVideoMode: false)

        XCTAssertFalse(windowEntity === spatialEntity)
        XCTAssertNotNil(windowEntity.components[VideoPlayerComponent.self])
        let transition = PlaybackPresentationTransition(previousPresentation: .window, targetPresentation: .docked, previousEnvironment: .none, targetEnvironment: .none)
        XCTAssertTrue(store.hostedEntity(for: .window, during: transition) === windowEntity)
        XCTAssertTrue(store.hostedEntity(for: .docked, during: transition) === spatialEntity)
        XCTAssertTrue(try XCTUnwrap(spatialEntity.components[VideoPlayerComponent.self]).videoRenderer === spatialRenderer)
        store.releaseDepartingEntity()
        XCTAssertNil(windowEntity.components[VideoPlayerComponent.self])
    }

    @MainActor
    func testRealityKitContentTypeResetsForReplacementTechnicalSession() {
        let store = PlaybackVideoEntityStore()
        let sourceRoot = Entity(), targetRoot = Entity()
        let scope = PlaybackRealityKitContentTypeScope(sessionID: "session-a", technicalSessionID: "technical-a")
        let sourceEntity = store.entity(for: AVSampleBufferVideoRenderer(), presentation: .window)
        sourceRoot.addChild(sourceEntity)
        store.synchronizeRealityKitContentTypeScope(scope)
        store.recordRealityKitContentType("equirectangular", for: scope)

        let replacementScope = PlaybackRealityKitContentTypeScope(sessionID: "session-a", technicalSessionID: "technical-b")
        let targetEntity = store.entity(for: AVSampleBufferVideoRenderer(), presentation: .panorama)
        targetRoot.addChild(targetEntity)
        store.synchronizeRealityKitContentTypeScope(replacementScope)
        XCTAssertFalse(sourceEntity === targetEntity)
        XCTAssertTrue(targetEntity.parent === targetRoot)
        XCTAssertEqual(store.realityKitContentType, "unobserved")
        XCTAssertEqual(store.realityKitContentTypeScope, replacementScope)
    }

    @MainActor
    func testRealityKitContentTypeResetsForTechnicalSessionAndRejectsStaleEvents() {
        let store = PlaybackVideoEntityStore()
        let original = PlaybackRealityKitContentTypeScope(sessionID: "session-a", technicalSessionID: "technical-a")
        let replacementTech = PlaybackRealityKitContentTypeScope(sessionID: "session-a", technicalSessionID: "technical-b")
        let replacementSession = PlaybackRealityKitContentTypeScope(sessionID: "session-b")

        store.synchronizeRealityKitContentTypeScope(original)
        store.recordRealityKitContentType("rectilinear", for: original)
        store.synchronizeRealityKitContentTypeScope(replacementTech)
        XCTAssertEqual(store.realityKitContentType, "unobserved")
        store.recordRealityKitContentType("rectilinear", for: original)
        XCTAssertEqual(store.realityKitContentType, "unobserved")
        store.recordRealityKitContentType("rectilinear", for: replacementTech)
        XCTAssertEqual(store.realityKitContentType, "rectilinear")
        store.synchronizeRealityKitContentTypeScope(replacementTech)
        XCTAssertEqual(store.realityKitContentType, "rectilinear", "Republishing the same technical-session scope must keep its event.")

        store.recordRealityKitContentType("equirectangular", forTechnicalSessionID: "technical-a")
        XCTAssertEqual(store.realityKitContentType, "rectilinear", "A callback captured by the retired technical session must be rejected.")
        store.recordRealityKitContentType("equirectangular", forTechnicalSessionID: "technical-b")
        XCTAssertEqual(store.realityKitContentType, "equirectangular")

        store.synchronizeRealityKitContentTypeScope(replacementSession)
        XCTAssertEqual(store.realityKitContentType, "unobserved")
        store.recordRealityKitContentType("rectilinear", for: replacementTech)
        store.recordRealityKitContentType("rectilinear", forTechnicalSessionID: "technical-b")
        XCTAssertEqual(store.realityKitContentType, "unobserved")
    }

    @MainActor
    func testRealityKitContentTypeChangePublishesItsExactTechnicalSessionScope() {
        let store = PlaybackVideoEntityStore()
        let scope = PlaybackRealityKitContentTypeScope(sessionID: "session-a")
        var observed: (String, PlaybackRealityKitContentTypeScope)?
        store.onRealityKitContentTypeChanged = { observed = ($0, $1) }
        store.synchronizeRealityKitContentTypeScope(scope)
        store.recordRealityKitContentType("equirectangular", for: scope)
        XCTAssertEqual(observed?.0, "equirectangular")
        XCTAssertEqual(observed?.1, scope)
    }

    @MainActor
    func testReleasingASceneEntityRemovesItsVideoRendererBinding() throws {
        let (entity, _) = configuredWindowEntity()
        PlaybackRealityPresenter.releaseVideoRenderer(from: entity)
        XCTAssertNil(entity.components[VideoPlayerComponent.self])
    }

    @MainActor
    func testPanoramaReturnWaitsWhenPortalModeIsNotYetReported() {
        let retry = PlaybackModeRequestRetry(), entity = Entity(), t0 = Date(timeIntervalSince1970: 1_000)
        for (offset, msg) in [(0.0, "A missing current mode must not replace the new component state."), (0.6, "RealityKit must be allowed to finish classifying the new target.")] {
            let action = retry.recoveryAction(
                entity: entity, presentation: .window, desiredImmersiveViewingMode: "portal", actualImmersiveViewingMode: nil,
                desiredSpatialVideoMode: "screen", actualSpatialVideoMode: "screen", requiresImmersiveViewingModeSettlement: true, now: t0.addingTimeInterval(offset)
            )
            guard case .none = action else { return XCTFail(msg) }
        }
    }

    @MainActor
    func testPanoramaReturnNeverUsesEntityReplacementAsModeRecovery() {
        let retry = PlaybackModeRequestRetry(), e1 = Entity(), e2 = Entity(), t0 = Date(timeIntervalSince1970: 1_000)
        for (entity, offset) in [(e1, 0.0), (e1, 0.6), (e2, 0.7), (e2, 1.3)] {
            let action = retry.recoveryAction(
                entity: entity, presentation: .window, desiredImmersiveViewingMode: "portal", actualImmersiveViewingMode: nil,
                desiredSpatialVideoMode: "screen", actualSpatialVideoMode: "screen", requiresImmersiveViewingModeSettlement: true, now: t0.addingTimeInterval(offset)
            )
            guard case .none = action else { return XCTFail("Changing the caller's Entity or missing Portal mode must not rewrite the component.") }
        }
    }

    @MainActor
    func testOrdinaryWindowDoesNotRecoverWhilePortalModeIsInitiallyUnreported() {
        let action = PlaybackModeRequestRetry().recoveryAction(
            entity: Entity(), presentation: .window, desiredImmersiveViewingMode: "portal", actualImmersiveViewingMode: nil,
            desiredSpatialVideoMode: "screen", actualSpatialVideoMode: "screen", requiresImmersiveViewingModeSettlement: false
        )
        guard case .none = action else { return XCTFail("An ordinary Window must wait for its first frame without rebuilding.") }
    }

    @MainActor
    func testPanoramaReappliesAnUnsettledSpatialVideoMode() {
        let action = PlaybackModeRequestRetry().recoveryAction(
            entity: Entity(), presentation: .panorama, desiredImmersiveViewingMode: "progressive",
            actualImmersiveViewingMode: "progressive", desiredSpatialVideoMode: "spatial", actualSpatialVideoMode: "screen"
        )
        guard case .requestModesAgain = action else { return XCTFail("Panorama must request Spatial mode again until RealityKit reports it.") }
    }

    @MainActor
    func testPanoramaDoesNotUseModeRequestsToRepairInvalidContentType() {
        let retry = PlaybackModeRequestRetry(), entity = Entity(), t0 = Date(timeIntervalSince1970: 1_000)
        for (offset, msg) in [(0.0, "Mode requests cannot repair renderer format signaling."), (0.6, "Invalid content type must not churn the existing component.")] {
            let action = retry.recoveryAction(
                entity: entity, presentation: .panorama, desiredImmersiveViewingMode: "progressive", actualImmersiveViewingMode: "progressive",
                desiredSpatialVideoMode: "screen", actualSpatialVideoMode: "screen", contentTypeMatchesProjection: false, now: t0.addingTimeInterval(offset)
            )
            guard case .none = action else { return XCTFail(msg) }
        }
    }

    @MainActor
    func testInPlaceRendererChangeReleasesTheRetiredEntityInEveryHost() throws {
        for host in [PlaybackSurfaceHost.mainWindow, .immersiveSpace] {
            let store = PlaybackVideoEntityStore(), runtime = PlaybackRuntime(), content = FakeSurfaceHostContent()
            var probes: [String] = []
            let presentation: PlaybackPresentation = host == .mainWindow ? .window : .docked
            let first = PlaybackVideoSurfaceReconciler.acquire(
                renderer: AVSampleBufferVideoRenderer(), presentation: presentation, videoComponentRevision: 1,
                host: host, hostIsActive: true, transition: nil, store: store, runtime: runtime, content: content
            ) { probes.append($0) }
            XCTAssertFalse(first.wasDenied, "\(host)")
            let firstEntity = store.hostedEntity(for: presentation, during: nil)
            content.hostedRoots.append(firstEntity)

            let second = PlaybackVideoSurfaceReconciler.acquire(
                renderer: AVSampleBufferVideoRenderer(), presentation: presentation, videoComponentRevision: 2,
                host: host, hostIsActive: true, transition: nil, store: store, runtime: runtime, content: content
            ) { probes.append($0) }
            XCTAssertFalse(second.wasDenied, "\(host)")
            XCTAssertFalse(store.hostedEntity(for: presentation, during: nil) === firstEntity, "\(host)")
            XCTAssertNil(store.departingEntity, "\(host)")
            XCTAssertEqual(content.removed.map { ObjectIdentifier($0) }, [ObjectIdentifier(firstEntity)], "\(host)")
            XCTAssertTrue(probes.contains { $0.hasPrefix("rendererOwnership.departingReleased scope=\(host.rawValue)") }, "\(host)")
        }
    }

    @MainActor
    func testARendererChangeDuringAHandoffKeepsTheDepartingEntityForTheOtherHost() throws {
        let store = PlaybackVideoEntityStore(), runtime = PlaybackRuntime(), windowContent = FakeSurfaceHostContent()
        _ = PlaybackVideoSurfaceReconciler.acquire(
            renderer: AVSampleBufferVideoRenderer(), presentation: .window, videoComponentRevision: 1,
            host: .mainWindow, hostIsActive: true, transition: nil, store: store, runtime: runtime, content: windowContent
        ) { _ in }
        let windowEntity = store.hostedEntity(for: .window, during: nil)
        windowContent.hostedRoots.append(windowEntity)

        let transition = PlaybackPresentationTransition(previousPresentation: .window, targetPresentation: .docked, previousEnvironment: .none, targetEnvironment: .none)
        let spatialContent = FakeSurfaceHostContent()
        let outcome = PlaybackVideoSurfaceReconciler.acquire(
            renderer: AVSampleBufferVideoRenderer(), presentation: .docked, videoComponentRevision: 2,
            host: .immersiveSpace, hostIsActive: true, transition: transition, store: store, runtime: runtime, content: spatialContent
        ) { _ in }
        XCTAssertFalse(outcome.wasDenied)
        XCTAssertFalse(store.hostedEntity(for: .docked, during: transition) === windowEntity)
        XCTAssertTrue(store.departingEntity === windowEntity)
        XCTAssertTrue(spatialContent.removed.isEmpty)
    }

    @MainActor
    func testAnInactiveHostIsDeniedBeforeClaimingTheRenderer() {
        let store = PlaybackVideoEntityStore(), runtime = PlaybackRuntime()
        var probes: [String] = []
        let outcome = PlaybackVideoSurfaceReconciler.acquire(
            renderer: AVSampleBufferVideoRenderer(), presentation: .panorama, videoComponentRevision: 1,
            host: .immersiveSpace, hostIsActive: false, transition: nil, store: store, runtime: runtime, content: FakeSurfaceHostContent()
        ) { probes.append($0) }
        guard case .topologyDenied(let decision) = outcome else { return XCTFail("expected a topology denial, got \(outcome)") }
        XCTAssertEqual(decision, .inactiveHost)
        XCTAssertTrue(probes.contains { $0.hasPrefix("spatialVideoTopology skipped reason=inactiveHost") })
        XCTAssertNil(runtime.rendererConsumerPresentation)
    }

    @MainActor
    func testAChangedRendererCreatesANewVideoEntityWithinOneRealityView() {
        let store = PlaybackVideoEntityStore()
        XCTAssertFalse(store.entity(for: AVSampleBufferVideoRenderer()) === store.entity(for: AVSampleBufferVideoRenderer()))
    }

    @MainActor
    func testRendererTargetBindingWaitsForRealityKitCommitBeforeRestartingDelivery() async {
        let gate = PlaybackRendererTargetBindingGate(settlementDelay: .milliseconds(50))
        var didRestart = false
        gate.schedule { didRestart = true }
        try? await Task.sleep(for: .milliseconds(10))
        XCTAssertFalse(didRestart, "A component commit cannot synchronously restart sample delivery.")
        try? await Task.sleep(for: .milliseconds(70))
        XCTAssertTrue(didRestart)
    }

    @MainActor
    func testRendererTargetBindingIsNotPostponedByPanoramaComponentChanges() async {
        let gate = PlaybackRendererTargetBindingGate(settlementDelay: .milliseconds(50))
        var didConfirm = false
        gate.schedule { didConfirm = true }
        for _ in 0..<4 {
            try? await Task.sleep(for: .milliseconds(15))
            gate.schedule { didConfirm = true }
        }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(didConfirm, "Later VideoPlayerComponent changes must not postpone the first bounded target confirmation.")
    }

    @MainActor
    func testNewRendererPreservesDepartingEntityAndCarriesItsRevision() throws {
        let renderer = AVSampleBufferVideoRenderer(), store = PlaybackVideoEntityStore()
        let entity = store.entity(for: renderer, presentation: .window, videoComponentRevision: 0)
        PlaybackRealityPresenter.configure(entity, renderer: renderer, presentation: .window, requestsSpatialVideoMode: false)
        XCTAssertNotNil(entity.components[VideoPlayerComponent.self])
        let replacementRenderer = AVSampleBufferVideoRenderer()
        let revisedEntity = store.entity(for: replacementRenderer, presentation: .window, videoComponentRevision: 1)
        XCTAssertFalse(revisedEntity === entity)
        XCTAssertNotNil(entity.components[VideoPlayerComponent.self])
        XCTAssertTrue(store.departingEntity === entity)
        XCTAssertTrue(store.hasApplied(videoComponentRevision: 1, to: replacementRenderer, presentation: .window))
    }

    @MainActor
    func testRevisionAloneNeverRebindsTheSameRenderer() throws {
        let renderer = AVSampleBufferVideoRenderer(), store = PlaybackVideoEntityStore()
        let entity = store.entity(for: renderer, presentation: .window, videoComponentRevision: 0)
        PlaybackRealityPresenter.configure(entity, renderer: renderer, presentation: .window, requestsSpatialVideoMode: false)
        _ = store.entity(for: renderer, presentation: .window, videoComponentRevision: 1)
        XCTAssertTrue(try XCTUnwrap(entity.components[VideoPlayerComponent.self]).videoRenderer === renderer)
        XCTAssertTrue(store.hasApplied(videoComponentRevision: 1, to: renderer, presentation: .window))
    }

    @MainActor
    func testWindowVideoSurfaceOmitsRealityKitHitTargetsSoSwiftUIOwnsTaps() throws {
        let (entity, renderer) = configuredWindowEntity()
        XCTAssertNil(entity.components[InputTargetComponent.self])
        XCTAssertNil(entity.components[CollisionComponent.self])
        XCTAssertNil(entity.components[AccessibilityComponent.self])
        let surface = Entity()
        PlaybackSurfaceAccessibility.install(on: surface)
        let accessibility = try XCTUnwrap(surface.components[AccessibilityComponent.self])
        XCTAssertTrue(accessibility.isAccessibilityElement)
        XCTAssertTrue(accessibility.systemActions.contains(.activate))
        XCTAssertTrue(PlaybackRealityPresenter.isBound(entity, to: renderer, presentation: .window))
    }

    @MainActor
    func testDockedVideoSurfaceOmitsRealityKitHitTargets() throws {
        let renderer = AVSampleBufferVideoRenderer(), entity = Entity()
        entity.components.set(InputTargetComponent())
        entity.components.set(CollisionComponent(shapes: [.generateBox(size: [1.8, 1, 0.01])]))
        PlaybackRealityPresenter.configure(entity, renderer: renderer, presentation: .docked, requestsSpatialVideoMode: false)
        XCTAssertNil(entity.components[InputTargetComponent.self])
        XCTAssertNil(entity.components[CollisionComponent.self])
        XCTAssertNil(entity.components[AccessibilityComponent.self])
        XCTAssertTrue(PlaybackRealityPresenter.isBound(entity, to: renderer, presentation: .docked))
    }

    @MainActor
    func testWindowUsesInteractionSurfaceSizedFromVideoScreen() throws {
        let videoEntity = Entity()
        videoEntity.scale = .init(repeating: 0.8)
        let (surface, shape) = try installWindowSurface(on: videoEntity)
        XCTAssertTrue(surface.parent === videoEntity)
        XCTAssertTrue(PlaybackWindowInteractionSurface.contains(surface))
        XCTAssertGreaterThan(PlaybackWindowInteractionSurface.frontOffset, 0)
        XCTAssertEqual(surface.position, [0, 0, PlaybackWindowInteractionSurface.frontOffset])
        XCTAssertNotNil(surface.components[InputTargetComponent.self])
        XCTAssertEqual(shape.bounds.extents, [2.4, 1, PlaybackWindowInteractionSurface.thickness])
    }

    @MainActor
    func testWindowInteractionSurfaceStopsBelowTheTopChrome() throws {
        let (surface, shape) = try installWindowSurface(occlusion: PlaybackWindowChromeOcclusion(topFraction: 0.2))
        XCTAssertEqual(shape.bounds.extents, [2.4, 0.8, PlaybackWindowInteractionSurface.thickness])
        XCTAssertEqual(surface.position, [0, -0.1, PlaybackWindowInteractionSurface.frontOffset])
        XCTAssertEqual(surface.position.y + shape.bounds.extents.y / 2, 0.3, accuracy: 1e-6)
    }

    @MainActor
    func testWindowInteractionSurfaceScalesTheCutoutForALetterboxedVideo() throws {
        let (_, shape) = try installWindowSurface(verticalFill: 0.5, occlusion: PlaybackWindowChromeOcclusion(topFraction: 0.2))
        XCTAssertEqual(shape.bounds.extents, [2.4, 0.6, PlaybackWindowInteractionSurface.thickness])
    }

    @MainActor
    func testWindowInteractionSurfaceKeepsItsColliderWhileASecondaryMenuIsPresented() throws {
        let (surface, shape) = try installWindowSurface(occlusion: PlaybackWindowChromeOcclusion(topFraction: 0.2, secondaryMenuIsPresented: true))
        XCTAssertNotNil(surface.components[InputTargetComponent.self])
        XCTAssertEqual(shape.bounds.extents, [2.4, 0.8, PlaybackWindowInteractionSurface.thickness])
    }

    @MainActor
    func testWindowInteractionSurfaceRestoresFullCoverageWhenChromeHides() throws {
        let videoEntity = Entity(), surface = PlaybackVideoEntityStore().windowInteractionSurface
        let chrome = PlaybackWindowChromeOcclusion(topFraction: 0.2, secondaryMenuIsPresented: true)
        PlaybackWindowInteractionSurface.install(surface, on: videoEntity, screenSize: [2.4, 1], verticalFill: 1, occlusion: chrome)
        PlaybackWindowInteractionSurface.install(surface, on: videoEntity, screenSize: [2.4, 1], verticalFill: 1, occlusion: .none)
        XCTAssertNotNil(surface.components[InputTargetComponent.self])
        let shape = try XCTUnwrap(try XCTUnwrap(surface.components[CollisionComponent.self]).shapes.first)
        XCTAssertEqual(shape.bounds.extents, [2.4, 1, PlaybackWindowInteractionSurface.thickness])
        XCTAssertEqual(surface.position, [0, 0, PlaybackWindowInteractionSurface.frontOffset])
    }

    @MainActor
    func testPanoramaUsesAnIndependentInteractionSurfaceOutsideTheViewerOrigin() {
        let (videoEntity, _) = configuredWindowEntity(presentation: .panorama)
        let interactionSurface = PlaybackPanoramaInteractionSurface.makeEntity()
        XCTAssertNil(videoEntity.components[InputTargetComponent.self])
        XCTAssertNil(videoEntity.components[CollisionComponent.self])
        XCTAssertEqual(interactionSurface.children.count, 6)
        for panel in interactionSurface.children {
            XCTAssertTrue(PlaybackPanoramaInteractionSurface.contains(panel))
            XCTAssertNotNil(panel.components[InputTargetComponent.self])
            XCTAssertNotNil(panel.components[CollisionComponent.self])
        }
    }

    @MainActor
    func testEachPresentationHasExactlyOneDirectSurfaceInputOwner() {
        let cases: [(PlaybackPresentation, Bool, PlaybackSurfaceInputOwner?)] = [
            (.window, false, .windowInteractionSurface), (.portal, false, .windowInteractionSurface),
            (.docked, false, .dockedInteractionSurface), (.docked, true, nil), (.panorama, false, .panoramaInteractionSurface)
        ]
        for (presentation, streaming, expected) in cases {
            XCTAssertEqual(PlaybackSurfaceInputOwnership.owner(for: presentation, isStreamingPlayback: streaming), expected)
        }
    }

    @MainActor
    func testImmersiveGesturesAcceptOnlyTheirPresentationInteractionSurface() throws {
        let panoramaPanel = try XCTUnwrap(PlaybackPanoramaInteractionSurface.makeEntity().children.first)
        let windowSurface = PlaybackWindowInteractionSurface.makeEntity()
        let dockedSurface = PlaybackDockedInteractionSurface.makeEntity()
        let unrelated = Entity(); unrelated.name = "EnchronHeadInput.probe"
        let cases: [(Entity, PlaybackPresentation, Bool, Bool)] = [
            (windowSurface, .window, false, true), (windowSurface, .portal, false, true),
            (dockedSurface, .docked, false, true), (dockedSurface, .docked, true, false),
            (windowSurface, .docked, false, false), (panoramaPanel, .docked, false, false),
            (panoramaPanel, .panorama, false, true)
        ]
        for (entity, presentation, streaming, expected) in cases {
            XCTAssertEqual(PlaybackSurfaceInputOwnership.acceptsSpatialTapTarget(entity, for: presentation, isStreamingPlayback: streaming), expected)
        }
        for presentation in PlaybackPresentation.allCases {
            XCTAssertFalse(PlaybackSurfaceInputOwnership.acceptsSpatialTapTarget(unrelated, for: presentation, isStreamingPlayback: false))
        }
    }

    @MainActor
    func testPanoramaMovesTheSameRendererToVideoPlayerComponent() throws {
        let (entity, renderer) = configuredWindowEntity()
        PlaybackRealityPresenter.configure(entity, renderer: renderer, presentation: .panorama, requestsSpatialVideoMode: false)
        XCTAssertTrue(PlaybackRealityPresenter.isBound(entity, to: renderer, presentation: .panorama))
        XCTAssertNil(entity.components[ModelComponent.self])
        let component = try XCTUnwrap(entity.components[VideoPlayerComponent.self])
        XCTAssertTrue(component.videoRenderer === renderer)
        XCTAssertEqual(component.desiredImmersiveViewingMode, .progressive)
        XCTAssertEqual(component.desiredSpatialVideoMode, .screen)
    }
}

@MainActor
private final class FakeSurfaceHostContent: PlaybackSurfaceHostContent {
    var hostedRoots: [Entity] = []
    private(set) var removed: [Entity] = []
    func removeHosted(_ entity: Entity) { removed.append(entity); hostedRoots.removeAll { $0 === entity } }
}

private extension PlaybackVideoSurfaceAcquisition {
    var wasDenied: Bool { if case .topologyDenied = self { return true }; return false }
}
