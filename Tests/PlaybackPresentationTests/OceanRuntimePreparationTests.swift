import EnvironmentSceneContract
import Foundation
@testable import OceanEnvironment
import RealityKit
import Testing

@MainActor
@Suite(.serialized)
struct OceanRuntimePreparationTests {
    @Test("calibration cache shares concurrent opens, ignores unrelated changes, and foam schedule respects diagnostics flag")
    func calibrationCacheReuseAndFoamSchedule() async throws {
        let cache = SwellSpectrumCalibrationCache()
        let params = try OceanProbeParameters(OceanEnvironmentScene.authoredSimulation)
        #expect(cache.readyValue(for: params) == nil)
        async let first = cache.value(for: params)
        async let second = cache.value(for: params)
        for v in await [first, second] {
            #expect(abs(v.peakWaveNumber - 0.05235988) < 1e-7 && abs(v.discreteVariance - 0.01) < 1e-7)
        }
        #expect(abs(try #require(cache.readyValue(for: params)).energyScale - 0.010000065) < 1e-7)

        var comp = OceanEnvironmentScene.authoredSimulation
        comp.windSpeed = 20; comp.foamAmount = 0.5; comp.amplitude = 2; comp.iblIntensityExponent = -2
        #expect(abs(try #require(cache.readyValue(for: try OceanProbeParameters(comp))).energyScale - 0.010000065) < 1e-7)

        var off = FoamEvidenceSchedule(environment: [:]); off.parametersDidChange(after: 240)
        #expect((1...500).filter { off.take(frame: $0) } == [])
        var on = FoamEvidenceSchedule(environment: ["ENCHRON_OCEAN_FOAM_DIAGNOSTICS": "1"]); on.parametersDidChange(after: 240)
        #expect((1...500).filter { on.take(frame: $0) } == [1, 120, 240, 360] && !on.take(frame: 120))
    }

    @Test("all swell and grid inputs invalidate calibration", arguments: ["wavelength", "height", "bandwidth", "spread", "direction", "depth", "lengthScales", "resolution"])
    func changedInputs(input: String) async throws {
        let cache = SwellSpectrumCalibrationCache()
        var comp = OceanEnvironmentScene.authoredSimulation
        _ = await cache.value(for: try OceanProbeParameters(comp))
        var resolution = 512
        switch input {
        case "wavelength": comp.swellWavelength = 100
        case "height": comp.swellHeight = 0.8
        case "bandwidth": comp.swellBandwidth = 0.3
        case "spread": comp.swellSpread = 30
        case "direction": comp.swellDirectionDegrees = 90
        case "depth": comp.waterDepth = 20
        case "lengthScales": comp.lengthScale0 = 800
        case "resolution": resolution = 256
        default: Issue.record("Unknown calibration input"); return
        }
        let params = try OceanProbeParameters(comp, resolution: resolution)
        #expect(cache.readyValue(for: params) == nil)
        let cal = await cache.value(for: params)
        #expect(abs(cal.discreteVariance - (input == "height" ? 0.04 : 0.01)) < 1e-7)
        #expect(abs(cal.peakWaveNumber - (input == "wavelength" ? 0.06283185 : 0.05235988)) < 1e-7)
    }

    @Test("simulation clock throttles 90 Hz, 96 Hz, and 120 Hz frames to 45 Hz simulation steps")
    func simulationClockThrottlesTo45Hz() {
        for (fps, frames) in [(90.0, 900), (96.0, 960), (120.0, 1200)] {
            var clock = SimulationClock()
            var committed = 0
            let dt = 1.0 / fps
            for index in 0..<frames {
                let sceneTime = Double(index) * dt
                if let offer = clock.offer(sceneTime: sceneTime) {
                    clock.commit(offer)
                    committed += 1
                }
            }
            #expect((449...451).contains(committed))
        }

        var suspended = SimulationClock()
        let first = suspended.offer(sceneTime: 0.0)
        #expect(first != nil)
        if let first { suspended.commit(first) }
        #expect(suspended.offer(sceneTime: 1.0 / 90.0) == nil)
        suspended.suspend()
        #expect(suspended.offer(sceneTime: 1.0 / 90.0) != nil)
    }

    @Test("ocean steady state performs zero ECS, material, and DFS lookups across 900 ticks")
    func oceanSteadyStateZeroWritesAcross900Ticks() async throws {
        RuntimeEnvironmentLighting.clearCache()
        defer { RuntimeEnvironmentLighting.clearCache() }

        let scene = OceanEnvironmentScene()
        let root = try await scene.load()
        let pose = try #require(scene.restPose)
        let screen = EnvironmentScreenState(
            center: pose.center,
            right: pose.right,
            up: pose.up,
            halfWidth: pose.halfWidth,
            halfHeight: pose.halfHeight
        )
        scene.apply(.light, to: root)
        await scene.prewarmRuntimeAsync(in: root)
        scene.update(screen, in: root)

        let world = root.name == OceanEnvironmentScene.worldEntityName
            ? root
            : root.findEntity(named: OceanEnvironmentScene.worldEntityName) ?? root

        var systemState = OceanProbeSystemState()
        for _ in 0..<200 {
            systemState.step(entity: world, deltaTime: 1.0 / 90.0)
            if systemState.hasPresentedFrame { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(systemState.hasPresentedFrame)
        systemState.step(entity: world, deltaTime: 1.0 / 90.0)

        scene.resetWriteCounters()
        systemState.resetCounters()
        RuntimeEnvironmentLighting.resetMetrics()

        let started = ContinuousClock.now
        for _ in 0..<900 {
            scene.apply(.light, to: root)
            scene.update(screen, in: root)
            systemState.step(entity: world, deltaTime: 1.0 / 90.0)
        }
        let elapsed = started.duration(to: .now)
        let msPerTick = (Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18) * 1000.0 / 900.0

        #expect(scene.materialWriteCount == 0)
        #expect(scene.appearanceWriteCount == 0)
        #expect(systemState.entityLookupCount == 0)
        #expect(systemState.appearanceSyncCount == 0)
        #expect(systemState.surfaceEnableWriteCount == 0)
        #expect(RuntimeEnvironmentLighting.componentWriteCount == 0)
        #expect(RuntimeEnvironmentLighting.lightLookupCount == 0)
        #expect(msPerTick < 2.0)

        var movedScreen = screen
        movedScreen.center.x += 0.5
        scene.update(movedScreen, in: root)
        systemState.step(entity: world, deltaTime: 1.0 / 90.0)
        #expect(scene.materialWriteCount == 1)
        #expect(systemState.appearanceSyncCount == 1)

        for _ in 0..<10 {
            scene.update(movedScreen, in: root)
            systemState.step(entity: world, deltaTime: 1.0 / 90.0)
        }
        #expect(scene.materialWriteCount == 1)
        #expect(systemState.appearanceSyncCount == 1)
    }

    @Test("runtime IBL swaps Light to Dark asynchronously without blocking and applies cached appearances synchronously")
    func runtimeIBLAsyncSwapAndCachedSyncApply() async throws {
        RuntimeEnvironmentLighting.clearCache()
        defer { RuntimeEnvironmentLighting.clearCache() }

        let root = Entity()
        let surface = Entity()
        root.addChild(surface)

        let lightSky = SkyAppearance(skyGain: 1.0)
        let darkSky = SkyAppearance(skyGain: 0.25)

        await RuntimeEnvironmentLighting.prewarmAsync(sky: lightSky)

        let initial = try RuntimeEnvironmentLighting.synchronize(
            surface: surface,
            to: root,
            sky: lightSky,
            intensityExponent: 0
        )
        #expect(initial.createdLight && initial.rebuiltEnvironment && !initial.scheduledAsyncRebuild)
        #expect(RuntimeEnvironmentLighting.appliedAppearance == lightSky)
        #expect(surface.components.has(ImageBasedLightReceiverComponent.self))

        RuntimeEnvironmentLighting.resetMetrics()
        for _ in 0..<100 {
            let steady = try RuntimeEnvironmentLighting.synchronize(
                surface: surface,
                to: root,
                sky: lightSky,
                intensityExponent: 0,
                cachedLight: initial.light
            )
            #expect(!steady.didWriteComponents && !steady.scheduledAsyncRebuild)
        }
        #expect(RuntimeEnvironmentLighting.componentWriteCount == 0)
        #expect(RuntimeEnvironmentLighting.lightLookupCount == 0)

        let toggleStart = ContinuousClock.now
        let darkToggle = try RuntimeEnvironmentLighting.synchronize(
            surface: surface,
            to: root,
            sky: darkSky,
            intensityExponent: 0,
            cachedLight: initial.light
        )
        let toggleDuration = toggleStart.duration(to: .now)
        #expect(darkToggle.scheduledAsyncRebuild && !darkToggle.rebuiltEnvironment)
        #expect(toggleDuration < .milliseconds(25))
        #expect(RuntimeEnvironmentLighting.asyncGenerationCount == 1)

        for _ in 0..<10 {
            let pending = try RuntimeEnvironmentLighting.synchronize(
                surface: surface,
                to: root,
                sky: darkSky,
                intensityExponent: 0,
                cachedLight: initial.light
            )
            #expect(!pending.scheduledAsyncRebuild && !pending.didWriteComponents)
        }
        #expect(RuntimeEnvironmentLighting.asyncGenerationCount == 1)

        await RuntimeEnvironmentLighting.waitForPendingGeneration()
        #expect(RuntimeEnvironmentLighting.appliedAppearance == darkSky)

        let backToLight = try RuntimeEnvironmentLighting.synchronize(
            surface: surface,
            to: root,
            sky: lightSky,
            intensityExponent: 0,
            cachedLight: initial.light
        )
        #expect(!backToLight.scheduledAsyncRebuild && backToLight.rebuiltEnvironment)
        #expect(RuntimeEnvironmentLighting.appliedAppearance == lightSky)

        let backToDark = try RuntimeEnvironmentLighting.synchronize(
            surface: surface,
            to: root,
            sky: darkSky,
            intensityExponent: 0,
            cachedLight: initial.light
        )
        #expect(!backToDark.scheduledAsyncRebuild && backToDark.rebuiltEnvironment)
        #expect(RuntimeEnvironmentLighting.appliedAppearance == darkSky)
    }
}
