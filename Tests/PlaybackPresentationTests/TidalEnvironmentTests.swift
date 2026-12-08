import EnvironmentSceneContract
import Foundation
@testable import Playback
import RealityKit
import Metal
import Testing
@testable import TidalEnvironment

@MainActor
@Suite(.serialized)
struct TidalEnvironmentTests {
    @Test("stage 1 background prewarm prepares the shader program and stage 2 loads and releases cleanly")
    func twoStagePrewarmAndMainActorBudget() async throws {
        EnvironmentSceneMapping.evict(.tidal)
        TidalEnvironmentScene.evictBackgroundCache()
        defer { EnvironmentSceneMapping.evict(.tidal) }
        TidalEnvironmentScene.prewarmBackground()
        try await TidalEnvironmentScene.waitForBackgroundPrewarm()
        weak var released: Entity?
        do {
            EnvironmentSceneMapping.prefetch([.tidal], owner: EnvironmentPrefetchOwner("stage2"))
            try await EnvironmentSceneMapping.waitForPrefetch(for: .tidal)
            let prepared = try #require(EnvironmentSceneMapping.takeReadyPrepared(for: .tidal))
            #expect(prepared.scene.restPose != nil && prepared.entity.findEntity(named: "SkyDome") != nil)
            released = prepared.entity
        }
        #expect(released == nil)
    }

    @Test("Tidal blends appearances with one atlas and preserves water reflection gains")
    func appearanceRoundTrip() async throws {
        EnvironmentSceneMapping.evict(.tidal)
        TidalEnvironmentScene.evictBackgroundCache()
        let scene = EnvironmentSceneMapping.scene(for: .tidal)
        EnvironmentSceneMapping.prefetch([.tidal], owner: EnvironmentPrefetchOwner("verification"))
        try await EnvironmentSceneMapping.waitForPrefetch(for: .tidal)
        weak var releasedRoot: Entity?
        do {
        var prepared: Task<Entity, Error>? = try #require(EnvironmentSceneMapping.takePrefetch(for: .tidal))
        var root: Entity? = try await prepared?.value
        prepared = nil
        releasedRoot = root
        let entity = try #require(root)
        let pose = try #require(scene.restPose)
        #expect(abs(pose.distance - 14.450059) < 0.01 && abs(pose.center.y - 3.372264) < 0.01 && pose.screenHeight == 8 && abs(entity.position.y - 0.6) < 0.0001)
        for elevation in [0.0, 30, 90] {
            let tilted = PlaybackDockedPoseSolver.solve(
                transform: .init(distance: 14.450059, elevationDegrees: elevation, scale: 8, viewerHeight: 0),
                geometry: scene.descriptor.geometry, restPose: pose, meshSize: [16, 9], roomOrigin: entity.position
            )
            let localScreen = tilted.roomRotation.inverse.act(tilted.center - tilted.roomPosition)
            #expect(simd_length(localScreen - (pose.center - entity.position)) < 0.001 && simd_length(tilted.roomRotation.inverse.act(tilted.up) - pose.up) < 0.001)
        }
        let water = try #require(entity.findEntity(named: "PoolWater"))
        let clearance = pose.bottomHeight - water.visualBounds(relativeTo: nil).max.y
        #expect(clearance > 0.05 && clearance < 0.055)
        let glass = try #require(entity.findEntity(named: "GlassPoolFarMesh"))
        let geo = scene.descriptor.geometry
        let placement = PlaybackDockedPoseSolver.solve(
            transform: .init(distance: geo.defaultDistanceMeters, elevationDegrees: geo.elevationRangeDegrees.lowerBound, scale: geo.defaultScreenHeightMeters,
                viewerHeight: geo.defaultViewerHeightMeters),
            geometry: geo, restPose: pose, meshSize: [16, 9], roomOrigin: entity.position
        )
        #expect(abs(placement.center.z - glass.visualBounds(relativeTo: nil).max.z - 0.1) < 0.001)

        func reflectionMaterials(in node: Entity) -> [ShaderGraphMaterial] {
            let local = node.components[ModelComponent.self]?.materials.compactMap { $0 as? ShaderGraphMaterial }.filter { $0.parameterNames.contains("ReflectionMode") } ?? []
            return local + node.children.flatMap { reflectionMaterials(in: $0) }
        }
        for m in reflectionMaterials(in: entity) { #expect(m.getParameter(name: "ScreenReflectionGain") == .float(0)) }
        let screen = EnvironmentScreenState(center: pose.center, right: pose.right, up: pose.up, halfWidth: pose.halfWidth, halfHeight: pose.halfHeight)
        scene.update(screen, in: entity)
        let activeReflections = reflectionMaterials(in: entity)
        #expect(!activeReflections.isEmpty)
        for m in activeReflections {
            #expect(m.getParameter(name: "ReflectionMode") == .float(0))
            if m.parameterNames.contains("PoolFrameOrigin") { #expect(m.getParameter(name: "ScreenReflectionGain") == .float(1)) }
            #expect(m.getParameter(name: "ScreenCenter") == .simd3Float(entity.convert(position: pose.center, from: nil)))
        }
        scene.update(nil, in: entity)
        for m in reflectionMaterials(in: entity) { #expect(m.getParameter(name: "ScreenReflectionGain") == .float(0)) }

        let savedTransform = entity.transform
        let localCenter = entity.convert(position: pose.center, from: nil)
        let rot = simd_quatf(angle: 25 * .pi / 180, axis: [1, 0, 0])
        entity.orientation = rot; entity.position = [0.4, 0.6, -0.2]
        scene.update(.init(center: entity.convert(position: localCenter, to: nil), right: rot.act(pose.right), up: rot.act(pose.up), halfWidth: pose.halfWidth, halfHeight: pose.halfHeight),
            in: entity)
        for m in reflectionMaterials(in: entity) {
            #expect(m.getParameter(name: "SceneFrameOrigin") == .simd3Float([0.4, 0.6, -0.2]))
            if case .simd3Float(let up)? = m.getParameter(name: "SceneFrameY") { #expect(simd_length(up - rot.act([0, 1, 0])) < 0.0001) } else { Issue.record("missing SceneFrameY") }
            if case .simd3Float(let actual)? = m.getParameter(name: "ScreenCenter") { #expect(simd_length(actual - localCenter) < 0.0001) } else { Issue.record("missing ScreenCenter") }
        }
        entity.transform = savedTransform; scene.update(nil, in: entity)

        var surfaces: [(Entity, Int, String, TextureResource)] = []
        var highlights: [(Entity, Int, String, Float)] = []
        func collect(_ node: Entity) {
            if let model = node.components[ModelComponent.self] {
                for (idx, val) in model.materials.enumerated() {
                    guard let mat = val as? ShaderGraphMaterial else { continue }
                    var params = mat.parameterNames.contains("PoolFrameOrigin") ? [] : ["LampSpecularGain", "EdgeHighlightGain", "HighlightStrength"]
                    if mat.parameterNames.contains("GlassOpacity") { params.append("SkyReflectionGain") }
                    if mat.parameterNames.contains("HighlightStrength") { params.append("EnvironmentReflectionGain") }
                    for p in params { if case .float(let s)? = mat.getParameter(name: p) { highlights.append((node, idx, p, s)) } }
                    for p in ["SceneAtlas_color", "FloorPlane_color", "WallLeftPlane_color", "RecessPlane_color"] {
                        if case .textureResource(let t)? = mat.getParameter(name: p) { surfaces.append((node, idx, p, t)) }
                    }
                }
            }
            node.children.forEach(collect)
        }
        collect(entity)
        #expect(surfaces.count > 100 && highlights.contains { $0.3 > 0 })
        #expect(Set(surfaces.map { $0.2 }) == ["SceneAtlas_color", "FloorPlane_color", "WallLeftPlane_color", "RecessPlane_color"])

        let device = try #require(MTLCreateSystemDefaultDevice())
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1280, height: 720, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]; desc.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: desc))
        let output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: texture))
        func makeRenderer(for node: Entity) throws -> RealityRenderer {
            let r = try RealityRenderer(); r.cameraSettings.isToneMappingEnabled = false
            let cam = PerspectiveCamera(); cam.camera.fieldOfViewInDegrees = 75; cam.position = [0, 1.6, 0]; cam.orientation = simd_quatf(angle: -.pi / 10, axis: [1, 0, 0])
            r.activeCamera = cam; r.entities.append(node); r.entities.append(cam); return r
        }
        func meanColor(using r: RealityRenderer, dt: Double = 1 / 90, frames: Int = 12) async throws -> Double {
            for _ in 0..<frames {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    do { try r.updateAndRender(deltaTime: dt, cameraOutput: output) { _ in c.resume() } } catch { c.resume(throwing: error) }
                }
            }
            var px = [UInt16](repeating: 0, count: 1280 * 720 * 4)
            texture.getBytes(&px, bytesPerRow: 1280 * 8, from: .init(origin: .init(x: 0, y: 0, z: 0), size: .init(width: 1280, height: 720, depth: 1)), mipmapLevel: 0)
            var total = 0.0
            for i in px.indices where i % 4 != 3 { total += Double(Float16(bitPattern: px[i])) }
            return total / Double(1280 * 720 * 3)
        }

        let renderer = try makeRenderer(for: entity)
        let lightMean = try await meanColor(using: renderer)
        scene.apply(.dark, to: entity)
        for _ in 0..<20 { scene.advance(0.1, in: entity) }
        let darkMean = try await meanColor(using: renderer, dt: 0.1, frames: 15)
        let waterMat = try #require(reflectionMaterials(in: water).first)
        #expect(waterMat.getParameter(name: "LampSpecularGain") == .float(1) && waterMat.getParameter(name: "SkyReflectionGain") == .float(1)
            && waterMat.getParameter(name: "ReflectionStrength") == .float(1.8))
        for (node, idx, param, light) in highlights {
            let mat = try #require(node.components[ModelComponent.self]?.materials[idx] as? ShaderGraphMaterial)
            #expect(mat.getParameter(name: param) == .float(light * 0.15))
        }
        for (node, idx, param, light) in surfaces {
            let graph = try #require(node.components[ModelComponent.self]?.materials[idx] as? ShaderGraphMaterial)
            guard case .textureResource(let dark)? = graph.getParameter(name: param) else { Issue.record("missing atlas"); continue }
            #expect(dark === light)
            if param == "SceneAtlas_color" {
                #expect(graph.parameterNames.contains("DarkMacroblocks") && graph.parameterNames.contains("DarkCodes"))
                if case .textureResource(let codes)? = graph.getParameter(name: "DarkCodes"), case .textureResource(let mb)? = graph.getParameter(name: "DarkMacroblocks") {
                    #expect(codes.width == 4096 && codes.height == 3604 && mb.width == 1024 && mb.height == 1024)
                } else { Issue.record("missing decode params") }
            } else if case .textureResource(let target)? = graph.getParameter(name: "Dark" + param) {
                #expect(target !== light)
            } else { Issue.record("missing dark water texture") }
        }
        #expect(lightMean > darkMean && darkMean > 0)

        scene.apply(.light, to: entity)
        for _ in 0..<20 { scene.advance(0.1, in: entity) }
        _ = try await meanColor(using: renderer, dt: 0.1, frames: 15)
        for (node, idx, param, light) in highlights {
            let mat = try #require(node.components[ModelComponent.self]?.materials[idx] as? ShaderGraphMaterial)
            #expect(mat.getParameter(name: param) == .float(light))
        }
        for (node, idx, param, light) in surfaces {
            let graph = try #require(node.components[ModelComponent.self]?.materials[idx] as? ShaderGraphMaterial)
            if case .textureResource(let restored)? = graph.getParameter(name: param) { #expect(restored === light) } else { Issue.record("missing light atlas") }
        }
        renderer.entities.removeAll(); renderer.activeCamera = nil

        let reuseStart = ContinuousClock.now
        EnvironmentSceneMapping.returnPrepared(entity, scene: scene, for: .tidal, owner: .app)
        #expect(EnvironmentSceneMapping.isPrepared(for: .tidal))
        let reused = try #require(EnvironmentSceneMapping.takeReadyPrepared(for: .tidal))
        #expect(reused.entity === entity && reuseStart.duration(to: .now) < .milliseconds(50))
        let r2 = try makeRenderer(for: reused.entity)
        scene.apply(.dark, to: reused.entity)
        let reusedDarkMean = try await meanColor(using: r2, dt: 1 / 90, frames: 1)
        #expect(abs(reusedDarkMean - darkMean) < 0.05)
        r2.entities.removeAll(); r2.activeCamera = nil

        surfaces.removeAll(); highlights.removeAll(); root = nil
        }
        #expect(releasedRoot == nil)
    }

    @Test("Tidal settled sky updates write at most 10 times across 900 ticks while transitions stay full rate")
    func settledSkyThrottlingAndFullRateTransition() async throws {
        let scene = TidalEnvironmentScene()
        let root = try await scene.load()
        let runtime = try #require(root.components[TidalRuntimeComponent.self]?.runtime)
        #expect(runtime.skySurfaceCount > 0)

        scene.advance(1.0 / 90.0, in: root)
        runtime.resetWriteCounters()

        let started = ContinuousClock.now
        for _ in 0..<900 {
            scene.advance(1.0 / 90.0, in: root)
        }
        let elapsed = started.duration(to: .now)
        let msPerTick = (Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18) * 1000.0 / 900.0

        #expect(runtime.skyWriteTickCount > 0 && runtime.skyWriteTickCount <= 10)
        #expect(runtime.materialWriteCount > 0 && runtime.materialWriteCount <= runtime.skySurfaceCount * 10)
        #expect(msPerTick < 1.0)

        runtime.resetWriteCounters()
        scene.apply(.dark, to: root)
        for _ in 0..<108 {
            scene.advance(1.0 / 90.0, in: root)
        }
        #expect(runtime.skyWriteTickCount >= 100)

        let pose = try #require(scene.restPose)
        let screen = EnvironmentScreenState(
            center: pose.center,
            right: pose.right,
            up: pose.up,
            halfWidth: pose.halfWidth,
            halfHeight: pose.halfHeight
        )
        scene.update(screen, in: root)
        runtime.resetWriteCounters()
        for _ in 0..<100 {
            scene.update(screen, in: root)
        }
        #expect(runtime.materialWriteCount == 0)
    }
}
