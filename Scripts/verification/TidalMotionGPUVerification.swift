import CoreImage
import EnvironmentSceneContract
import Foundation
import Metal
import RealityKit

@main
struct TidalMotionGPUVerification {
    @MainActor static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let resources = URL(fileURLWithPath: "Packages/TidalEnvironment/Sources/TidalEnvironment/Resources", isDirectory: true)
        let root = try await Entity(contentsOf: resources.appendingPathComponent("tidal.reality"))
        root.position.y += TidalScenePlacement.rootHeight
        for (name, offset) in TidalScenePlacement.debrisOffsets {
            let entity = root.findEntity(named: name)!
            entity.setPosition(entity.position(relativeTo: root) + offset, relativeTo: root)
        }
        root.disableEnvironmentPreviewScreen()
        let light = root.findEntity(named: "BedroomDoorSillMesh")!.components[ModelComponent.self]!.materials[0] as! ShaderGraphMaterial
        guard case .textureResource(let atlas)? = light.getParameter(name: "SceneAtlas_color") else { fatalError() }
        let parameters = try TidalDarkParameters.load(from: resources.appendingPathComponent("dark-parameters.bin"))
        let template = try await TidalDarkMaterial.prepare(parameters: parameters, lightTexture: atlas)
        var darkTextures: [String: TextureResource] = [:]
        for (parameter, file) in [("FloorPlane_color", "floor-dark"), ("WallLeftPlane_color", "wall-left-dark"), ("RecessPlane_color", "recess-dark")] {
            darkTextures[parameter] = try await TextureResource(contentsOf: resources.appendingPathComponent(file + ".ktx"), options: .init(semantic: .color))
        }
        let runtimeStart = ContinuousClock.now
        let runtime = try TidalEnvironmentRuntime(root: root, template: template, darkTextures: darkTextures)
        print("Runtime setup: \(runtimeStart.duration(to: .now))")
        let skyBaseOrientation = root.findEntity(named: "SkyDome")!.orientation
        let warmStart = ContinuousClock.now
        try await runtime.prewarm()
        print("Runtime prewarm: \(warmStart.duration(to: .now))")
        runtime.updateScreen(nil, in: root)
        var debris: [DebrisGroup: [Entity]] = [:]
        func capture(_ entity: Entity) {
            if DebrisGroup.isMember(entity.name), let group = DebrisGroup.region(of: entity) {
                debris[group, default: []].append(entity)
            }
            for child in entity.children { capture(child) }
        }
        capture(root)
        let orbit = DebrisOrbit(groups: debris)
        let posed = orbit.members.map { member
            -> (DebrisMember, SIMD3<Float>, simd_quatf, Entity?, Float) in
            let parent = member.entity.parent
            let radius = parent?.parent.map {
                simd_length(member.entity.position(relativeTo: $0))
            } ?? 0
            return (member, member.entity.position, member.entity.orientation, parent, radius)
        }
        let orbitStart = ContinuousClock.now
        let renderer = try RealityRenderer()
        renderer.cameraSettings.isToneMappingEnabled = false
        let camera = PerspectiveCamera()
        camera.camera.fieldOfViewInDegrees = 75
        camera.position = [0, 1.6, 0]
        camera.orientation = simd_quatf(angle: -.pi / 10, axis: [1, 0, 0])
        renderer.activeCamera = camera
        renderer.entities.append(root)
        renderer.entities.append(camera)
        let device = MTLCreateSystemDefaultDevice()!
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1280, height: 720, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let texture = device.makeTexture(descriptor: descriptor)!
        let output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: texture))
        let context = CIContext(mtlDevice: device)
        var times: [Double] = []
        var frameTimes: [String: [Double]] = [:]
        func render(_ name: String, deltaTime: Double = 0) async throws -> [Float] {
            for _ in 0..<3 {
                let start = ContinuousClock.now
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    do { try renderer.updateAndRender(deltaTime: deltaTime, cameraOutput: output, onComplete: { _ in continuation.resume() }) }
                    catch { continuation.resume(throwing: error) }
                }
                let elapsed = start.duration(to: .now).components
                let milliseconds = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
                times.append(milliseconds)
                frameTimes[name, default: []].append(milliseconds)
            }
            let image = CIImage(mtlTexture: texture, options: [.colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!])!
            let upright = image.transformed(by: .init(translationX: 0, y: 720).scaledBy(x: 1, y: -1))
            try context.writePNGRepresentation(of: upright, to: directory.appendingPathComponent(name + ".png"), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            var bytes = [UInt16](repeating: 0, count: 1280 * 720 * 4)
            texture.getBytes(&bytes, bytesPerRow: 1280 * 8, from: .init(origin: .init(x: 0, y: 0, z: 0), size: .init(width: 1280, height: 720, depth: 1)), mipmapLevel: 0)
            let pixels = bytes.enumerated().compactMap { index, value in index % 4 == 3 ? nil : Float(Float16(bitPattern: value)) }
            precondition(pixels.allSatisfy(\.isFinite))
            return pixels
        }
        func mean(_ pixels: [Float]) -> Double { pixels.reduce(0) { $0 + Double($1) } / Double(pixels.count) }
        func material() -> ShaderGraphMaterial { root.findEntity(named: "BedroomDoorSillMesh")!.components[ModelComponent.self]!.materials[0] as! ShaderGraphMaterial }
        runtime.advance(by: 0)
        var rows: [[String: Double]] = []
        _ = try await render("prepared")
        runtime.request(.dark)
        for index in 0...12 {
            if index > 0 { runtime.advance(by: 0.1) }
            let pixels = try await render("dissolve-\(index)")
            let material = material()
            guard case .float(let weight)? = material.getParameter(name: "DarkMix"),
                  case .textureResource(let bound)? = material.getParameter(name: "SceneAtlas_color") else { fatalError() }
            precondition(bound === atlas)
            let t = Double(index) / 12
            precondition(abs(Double(weight) - t * t * (3 - 2 * t)) < 0.00001)
            precondition(mean(pixels) > 0.0001)
            rows.append(["time": Double(index) / 10, "weight": Double(weight), "mean": mean(pixels)])
        }
        runtime.request(.light)
        runtime.advance(by: 0.3)
        let before = material().getParameter(name: "DarkMix")
        runtime.request(.dark)
        precondition(material().getParameter(name: "DarkMix") == before)
        runtime.advance(by: 1.2)
        precondition(material().getParameter(name: "DarkMix") == .float(1))
        runtime.advance(by: 1800 - 2.7)
        let skySpin = root.findEntity(named: "SkyDome")!.orientation * skyBaseOrientation.inverse
        precondition(abs(skySpin.imag.x) < 0.00001 && abs(skySpin.imag.z) < 0.00001)
        precondition(abs(skySpin.imag.y) > 0.001)
        TidalMotionSystem.registerSystem()
        root.components.set(TidalRuntimeComponent(runtime: runtime))
        runtime.request(.light)
        for index in 0..<5 { _ = try await render("system-\(index)", deltaTime: 0.1) }
        precondition(material().getParameter(name: "DarkMix") == .float(0))
        let elapsed = orbitStart.duration(to: .now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        var localError: Float = 0
        var radiusError: Float = 0
        var sharedError: Float = 0
        var largestAngle: Float = 0
        var roots: [ObjectIdentifier: simd_quatf] = [:]
        for (member, position, orientation, parent, radius) in posed {
            localError = max(localError, simd_length(member.entity.position - position))
            localError = max(localError, simd_length(member.entity.orientation.vector - orientation.vector))
            guard let parent, let region = parent.parent else { continue }
            radiusError = max(radiusError, abs(
                simd_length(member.entity.position(relativeTo: region)) - radius
            ))
            let rotation = parent.orientation
            let identifier = ObjectIdentifier(parent)
            if let known = roots[identifier] {
                sharedError = max(sharedError, simd_length(rotation.vector - known.vector))
            } else {
                roots[identifier] = rotation
                largestAngle = max(largestAngle, 2 * acos(min(1, abs(rotation.real))) * 180 / .pi)
            }
        }
        precondition(orbit.members.count == 301, "debris group membership is incomplete")
        precondition(localError < 0.0001, "the orbit moved a debris inside its class root")
        precondition(radiusError < 0.001, "a debris changed its distance from the region root")
        precondition(roots.count == 3 * DebrisOrbit.classCount, "the orbit did not build 24 class roots")
        precondition(roots.values.allSatisfy { simd_length($0.imag) > 1e-6 }, "a class root never turned")
        precondition(sharedError < 0.00001, "members of one class disagree about their root")
        let rateBound = Float(1.05 * 0.070 * seconds + 0.001)
        precondition(largestAngle <= rateBound, "debris turned faster than the near base rate")
        root.components.remove(TidalRuntimeComponent.self)
        let sky = root.findEntity(named: "SkyDome")!
        sky.setParent(nil, preservingWorldTransform: true)
        renderer.entities.removeAll()
        renderer.entities.append(sky)
        renderer.entities.append(camera)
        camera.orientation = .init(angle: 0, axis: [0, 1, 0])
        var model = sky.components[ModelComponent.self]!
        var skyMaterial = model.materials[0] as! ShaderGraphMaterial
        try skyMaterial.setParameter(name: "SkyYaw", value: .float(.pi / 2))
        try skyMaterial.setParameter(name: "SkyBlurAngle", value: .float(0))
        model.materials[0] = skyMaterial
        sky.components.set(model)
        let sharp = try await render("sky-sharp")
        try skyMaterial.setParameter(name: "SkyBlurAngle", value: .float(.pi * 1.5 / 1.2 / 120))
        model.materials[0] = skyMaterial
        sky.components.set(model)
        let blurred = try await render("sky-blurred")
        func gradient(_ pixels: [Float]) -> Double {
            var total = 0.0
            for row in 0..<720 {
                for column in 0..<1279 {
                    let i = (row * 1280 + column) * 3
                    for c in 0..<3 { total += Double(abs(pixels[i + c] - pixels[i + 3 + c])) }
                }
            }
            return total / Double(720 * 1279 * 3)
        }
        precondition(gradient(blurred) < gradient(sharp))
        precondition(mean(blurred) > mean(sharp) * 0.5 && mean(blurred) < mean(sharp) * 2)
        times.sort()
        var report: [String: Any] = [:]
        report["system_driven_transition"] = true
        report["frames"] = rows
        report["frame_times_ms"] = frameTimes
        report["sky_spin_axis"] = [skySpin.imag.x, skySpin.imag.y, skySpin.imag.z]
        report["sky_sharp_mean"] = mean(sharp)
        report["sky_blurred_mean"] = mean(blurred)
        report["sky_sharp_gradient"] = gradient(sharp)
        report["sky_blurred_gradient"] = gradient(blurred)
        report["median_frame_ms"] = times[times.count / 2]
        report["maximum_frame_ms"] = times.last!
        report["orbit_seconds"] = seconds
        report["orbit_shared_error"] = sharedError
        report["orbit_largest_angle_degrees"] = largestAngle
        report["orbit_members"] = orbit.members.count
        report["orbit_class_roots"] = roots.count
        report["orbit_local_error_m"] = localError
        report["orbit_radius_error_m"] = radiusError
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: directory.appendingPathComponent("motion.json"))
        print("Motion GPU verification passed; median render ms=\(times[times.count / 2])")
    }
}
