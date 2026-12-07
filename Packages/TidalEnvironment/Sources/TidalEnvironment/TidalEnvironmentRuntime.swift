import EnvironmentSceneContract
import Foundation
import Metal
import OSLog
import RealityKit
import simd

struct TidalRuntimeComponent: Component {
    let runtime: TidalEnvironmentRuntime
}

struct TidalMotionSystem: System {
    private static let query = EntityQuery(where: .has(TidalRuntimeComponent.self))

    init(scene: RealityKit.Scene) {}

    func update(context: SceneUpdateContext) {
        for entity in context.entities(matching: Self.query, updatingSystemWhen: .rendering) {
            entity.components[TidalRuntimeComponent.self]?.runtime.advance(by: context.deltaTime)
        }
    }
}

final class TidalEnvironmentRuntime {
    private final class Surface {
        weak var entity: Entity?
        let index: Int
        let highlights: [String: Float]
        let reflectionGain: Float?
        let hasSceneFrame: Bool
        let hasSky: Bool
        let hasDarkMix: Bool
        let hasLightSpillGamma: Bool

        init(entity: Entity, index: Int, material: ShaderGraphMaterial) {
            self.entity = entity
            self.index = index
            let dimsHighlights = material.parameterNames.contains("GlassOpacity")
                || material.parameterNames.contains("HighlightStrength")
            let names = dimsHighlights ? [
                "LampSpecularGain", "EdgeHighlightGain", "SkyReflectionGain",
                "HighlightStrength", "EnvironmentReflectionGain",
            ].filter { material.parameterNames.contains($0) } : []
            highlights = names.reduce(into: [:]) { result, name in
                if case .float(let value)? = material.getParameter(name: name) { result[name] = value }
            }
            if case .float(let value)? = material.getParameter(name: "ScreenReflectionGain") {
                reflectionGain = value
            } else {
                reflectionGain = nil
            }
            hasSceneFrame = material.parameterNames.contains("SceneFrameOrigin")
            hasSky = material.parameterNames.contains("SkyOrientationAxis")
            hasDarkMix = material.parameterNames.contains("DarkMix")
            hasLightSpillGamma = material.parameterNames.contains("LightSpillGamma")
        }
    }

    private let surfaces: [Surface]
    private let orbit: DebrisOrbit
    private var clock = DebrisClock()
    private weak var skyDome: Entity?
    private var skyBaseOrientation = simd_quatf(angle: 0, axis: [0, 1, 0])
    private var timeline = TidalMotionTimeline()
    private var lastMix: Float?
    private let logger = Logger(subsystem: "com.xiongzhipeng.Enchron", category: "TidalMotion")

    private init(
        surfaces: [Surface],
        orbit: DebrisOrbit,
        skyDome: Entity,
        skyBaseOrientation: simd_quatf
    ) {
        self.surfaces = surfaces
        self.orbit = orbit
        self.skyDome = skyDome
        self.skyBaseOrientation = skyBaseOrientation
        write(timeline.sample)
    }

    static func make(
        root: Entity,
        template: ShaderGraphMaterial,
        darkTextures: [String: TextureResource]
    ) async throws -> TidalEnvironmentRuntime {
        func hasParameter(_ entity: Entity, _ name: String) -> Bool {
            if entity.components[ModelComponent.self]?.materials.contains(where: {
                ($0 as? ShaderGraphMaterial)?.parameterNames.contains(name) == true
            }) == true { return true }
            return entity.children.contains { hasParameter($0, name) }
        }
        guard let skyDome = root.findEntity(named: "SkyDome") else {
            throw TidalDarkMaterial.Failure.missingParameter("SkyDome")
        }
        let skyBaseOrientation = skyDome.orientation
        for (entityName, parameter) in [
            ("PoolWater", "DarkMix"), ("PoolWater", "SkyOrientationAxis"),
            ("GlassPoolSide", "SkyOrientationAxis"), ("CartGlass350", "SkyOrientationAxis"), ("CartDrinkBottleBody", "SkyOrientationAxis")
        ] {
            guard let entity = root.findEntity(named: entityName), hasParameter(entity, parameter) else {
                throw TidalDarkMaterial.Failure.missingParameter(entityName + "." + parameter)
            }
        }
        var modelEntities: [Entity] = []
        func gatherModels(_ entity: Entity) {
            if entity.components.has(ModelComponent.self) {
                modelEntities.append(entity)
            }
            for child in entity.children { gatherModels(child) }
        }
        gatherModels(root)
        var collected: [Surface] = []
        for (processed, entity) in modelEntities.enumerated() {
            if var model = entity.components[ModelComponent.self] {
                for index in model.materials.indices {
                    guard var material = model.materials[index] as? ShaderGraphMaterial else { continue }
                    if case .textureResource(let atlas)? = material.getParameter(name: "SceneAtlas_color") {
                        let gain = material.getParameter(name: "EmissionGain") ?? .float(1)
                        material = template
                        try material.setParameter(name: "SceneAtlas_color", value: .textureResource(atlas))
                        try material.setParameter(name: "EmissionGain", value: gain)
                    }
                    for (name, texture) in darkTextures where material.parameterNames.contains(name) {
                        try material.setParameter(name: "Dark" + name, value: .textureResource(texture))
                    }
                    if material.parameterNames.contains("DarkMix") {
                        try material.setParameter(name: "DarkMix", value: .float(0))
                    }
                    model.materials[index] = material
                    let surface = Surface(entity: entity, index: index, material: material)
                    if surface.hasDarkMix || surface.hasSky || surface.hasSceneFrame
                        || surface.reflectionGain != nil || surface.hasLightSpillGamma || !surface.highlights.isEmpty {
                        collected.append(surface)
                    }
                }
                entity.components.set(model)
            }
            if (processed + 1).isMultiple(of: 12) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let groups = Self.debrisGroups(in: root)
        let orbit = try await DebrisOrbit.make(groups: groups)
        let runtime = TidalEnvironmentRuntime(
            surfaces: collected,
            orbit: orbit,
            skyDome: skyDome,
            skyBaseOrientation: skyBaseOrientation
        )
        let counts = DebrisGroup.allCases
            .map { "\($0)=" + String(groups[$0]?.count ?? 0) }
            .joined(separator: " ")
        runtime.logger.notice("Debris orbit \(counts, privacy: .public)")
        return runtime
    }

    func request(_ appearance: EnvironmentAppearance) {
        timeline.request(appearance)
        write(timeline.sample)
    }

    var timeScale: Double {
        get { clock.timeScale }
        set { clock.timeScale = newValue }
    }

    func advance(by delta: Double) {
        timeline.advance(by: delta)
        write(timeline.sample)
        if let seconds = clock.tick(.now) { orbit.write(at: seconds) }
    }

    private func write(_ sample: TidalMotionTimeline.Sample) {
        let sky = simd_quatf(angle: sample.skyYaw, axis: [0, 1, 0]) * skyBaseOrientation
        skyDome?.orientation = sky
        let changed = lastMix != sample.darkMix
        for surface in surfaces where surface.hasSky || changed {
            modify(surface) { material in
                if changed {
                    if surface.hasDarkMix {
                        try material.setParameter(name: "DarkMix", value: .float(sample.darkMix))
                    }
                    for (name, gain) in surface.highlights {
                        try material.setParameter(name: name, value: .float(gain * (1 - sample.darkMix + 0.15 * sample.darkMix)))
                    }
                }
                if surface.hasSky {
                    try material.setParameter(name: "SkyOrientationAxis", value: .simd3Float(sky.imag))
                    try material.setParameter(name: "SkyOrientationW", value: .float(sky.real))
                }
            }
        }
        lastMix = sample.darkMix
    }

    func updateScreen(_ screen: EnvironmentScreenState?, in root: Entity) {
        let orientation = root.orientation(relativeTo: nil)
        let position = root.position(relativeTo: nil)
        for surface in surfaces where surface.hasSceneFrame || surface.reflectionGain != nil || surface.hasLightSpillGamma {
            modify(surface) { material in
                if surface.hasSceneFrame {
                    try material.setParameter(name: "SceneFrameOrigin", value: .simd3Float(position))
                    try material.setParameter(name: "SceneFrameX", value: .simd3Float(orientation.act([1, 0, 0])))
                    try material.setParameter(name: "SceneFrameY", value: .simd3Float(orientation.act([0, 1, 0])))
                    try material.setParameter(name: "SceneFrameZ", value: .simd3Float(orientation.act([0, 0, 1])))
                }
                if surface.hasLightSpillGamma {
                    try material.setParameter(name: "LightSpillGamma", value: .float(screen?.lightSpillGamma ?? 1))
                }
                guard let gain = surface.reflectionGain else { return }
                try material.setParameter(name: "ScreenReflectionGain", value: .float(screen != nil ? gain : 0))
                if material.parameterNames.contains("ReflectionMode") {
                    try material.setParameter(name: "ReflectionMode", value: .float(0))
                }
                guard let screen, material.parameterNames.contains("ScreenCenter") else { return }
                try material.setParameter(name: "ScreenCenter", value: .simd3Float(root.convert(position: screen.center, from: nil)))
                try material.setParameter(name: "ScreenForward", value: .simd3Float(root.convert(direction: screen.normal, from: nil)))
                try material.setParameter(name: "ScreenHalfWidth", value: .float(screen.halfWidth))
                try material.setParameter(name: "ScreenHalfHeight", value: .float(screen.halfHeight))
            }
        }
    }

    func prepareForReuse(in root: Entity) {
        updateScreen(nil, in: root)
        timeline.prepareForReuse()
        lastMix = nil
        write(timeline.sample)
    }

    private static func debrisGroups(in root: Entity) -> [DebrisGroup: [Entity]] {
        var groups: [DebrisGroup: [Entity]] = [:]
        func visit(_ entity: Entity) {
            if DebrisGroup.isMember(entity.name), let group = DebrisGroup.region(of: entity) {
                groups[group, default: []].append(entity)
            }
            for child in entity.children { visit(child) }
        }
        visit(root)
        return groups
    }

    private func modify(_ surface: Surface, edit: (inout ShaderGraphMaterial) throws -> Void) {
        guard let entity = surface.entity, var model = entity.components[ModelComponent.self],
              var material = model.materials[surface.index] as? ShaderGraphMaterial else { return }
        do {
            try edit(&material)
            model.materials[surface.index] = material
            entity.components.set(model)
        } catch { logger.error("Material update failed: \(error.localizedDescription, privacy: .public)") }
    }
}
