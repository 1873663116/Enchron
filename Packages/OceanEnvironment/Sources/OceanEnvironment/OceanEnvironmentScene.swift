import EnvironmentSceneContract
import Foundation
import RealityKit
import simd

@MainActor
public final class OceanEnvironmentScene: EnvironmentScene {
    public static let resourceName = "ocean"
    public static let worldEntityName = "world"
    public static let skyDomeEntityName = "OceanSkyDome"
    public static let softLightEntityName = "OceanSoftLight"
    public static let materialSourceEntityName = "OceanMaterialSource"
    public static let skyGainParameter = "SkyGain"
    public static let screenCenterXParameter = "ScreenCenterX"
    public static let screenCenterYParameter = "ScreenCenterY"
    public static let screenCenterZParameter = "ScreenCenterZ"
    public static let screenHalfWidthParameter = "ScreenHalfWidth"
    public static let screenHalfHeightParameter = "ScreenHalfHeight"
    public static let screenRightXParameter = "ScreenRightX"
    public static let screenRightZParameter = "ScreenRightZ"
    public static let videoTextureParameter = "VideoTexture"
    public static let reflectionStrengthParameter = "ReflectionStrength"
    public static let areaLightStrengthParameter = "AreaLightStrength"
    public static let lightSpillGammaParameter = "LightSpillGamma"

    public nonisolated static let descriptor = EnvironmentSceneDescriptor(
        identifier: "ocean",
        geometry: EnvironmentSceneGeometry(
            ceilingHeightMeters: nil, distanceStrategy: .movesViewer,
            defaultDistanceMeters: 30, distanceRangeMeters: 12...47,
            defaultScreenHeightMeters: 20, screenHeightRangeMeters: 20...20,
            defaultViewerHeightMeters: 1, viewerHeightRangeMeters: -3...5,
            elevationRangeDegrees: 0...90
        ),
        supportsDarkAppearance: true,
        surroundingsLighting: EnvironmentSurroundingsLighting(
            lightTint: EnvironmentSurroundingsTint(red: 0.435, green: 0.449, blue: 0.500),
            darkTint: EnvironmentSurroundingsTint(red: 0.230, green: 0.240, blue: 0.269)
        )
    )

    public static let authoredSimulation = OceanProbeComponent(
        isEnabled: true, seed: 28, amplitude: 1.1, timeScale: 0.5,
        windSpeed: 5, windDirectionDegrees: 180, fetch: 8000, windAlignment: 0.75,
        crossSeaAmount: 0.5, crossSeaAngleDegrees: 37.242256,
        swellDirectionDegrees: 165, swellWavelength: 120, swellHeight: 0.4, swellSpread: 15, swellBandwidth: 0.18,
        waterDepth: 50, choppiness: 1.3, repeatTime: 200,
        foamBias: 0.2, foamPower: 1, foamAmount: 0.01, foamDecay: 0.1,
        lengthScale0: 1000, lengthScale1: 97, lengthScale2: 31, lengthScale3: 10.5,
        envelopeAmount: 0.35, envelopeScaleMeters: 2500, iblIntensityExponent: 0
    )

    private static var runtimeIsRegistered = false
    private static let authoredScreenHeightMeters: Float = 16

    private struct AuthoredLighting {
        var skyGain: Float = 1
        var lightIntensity: Float = 1200
        var reflectionStrength: Float = 1
        var areaLightStrength: Float = 1
    }

    private struct MaterialWriteSignature: Equatable {
        var hasScreen: Bool
        var center: SIMD3<Float>
        var halfWidth: Float
        var halfHeight: Float
        var right: SIMD2<Float>?
        var reflectionStrength: Float
        var areaLightStrength: Float
        var lightSpillGamma: Float
        var videoTextureID: ObjectIdentifier?
    }

    private var authoredLighting: AuthoredLighting?
    private var lastMaterialWrite: MaterialWriteSignature?
    private var lastMaterialSource: ObjectIdentifier?
    public private(set) var restPose: EnvironmentScreenRestPose?
    private let audio = OceanEnvironmentAudio()

    public init() {}
    public var descriptor: EnvironmentSceneDescriptor { Self.descriptor }

    public static func prewarmBackground() {
        Task.detached(priority: .utility) { await OceanProbeRenderer.prewarmMetal() }
        if let parameters = try? OceanProbeParameters(Self.authoredSimulation) {
            Task { @MainActor in _ = await SwellSpectrumCalibrationCache.shared.value(for: parameters) }
        }
    }

    public static func registerRuntimeIfNeeded() {
        guard !runtimeIsRegistered else { return }
        runtimeIsRegistered = true
        OceanProbeApplicationRuntime.register(environmentTextureBundle: .module)
        SkyRotationSystem.registerSystem()
    }

    public func load() async throws -> Entity {
        Self.registerRuntimeIfNeeded()
        let parameters = try OceanProbeParameters(Self.authoredSimulation)
        async let calibration = SwellSpectrumCalibrationCache.shared.value(for: parameters)
        async let metalPrewarm: Void = OceanProbeRenderer.prewarmMetal()
        guard let url = Bundle.module.url(forResource: Self.resourceName, withExtension: "reality") else {
            throw EnvironmentSceneLoadingError.resourceMissing(Self.resourceName)
        }
        let root = try await Entity(contentsOf: url)
        guard var pose = EnvironmentScreenRestPose.dockingRegion(in: root, screenHeight: Self.authoredScreenHeightMeters) else {
            throw EnvironmentSceneLoadingError.entityMissing(EnvironmentSceneEntityName.dockingRegion)
        }
        let halfHeight = Float(Self.descriptor.geometry.defaultScreenHeightMeters) / 2
        pose.center.y += halfHeight - pose.halfHeight
        pose.halfWidth *= halfHeight / pose.halfHeight
        pose.halfHeight = halfHeight
        restPose = pose
        await audio.prepare(in: root, restPose: pose, bundle: .module)
        guard root.findEntity(named: Self.materialSourceEntityName) != nil else {
            throw EnvironmentSceneLoadingError.entityMissing(Self.materialSourceEntityName)
        }
        let world = root.name == Self.worldEntityName ? root : root.findEntity(named: Self.worldEntityName) ?? root
        world.components.set(Self.authoredSimulation)
        root.disableEnvironmentPreviewScreen()
        SkyRotation.install(in: root)
        authoredLighting = captureAuthoredLighting(in: root)
        _ = await calibration
        await metalPrewarm
        try Task.checkCancellation()
        return root
    }

    public func apply(_ appearance: EnvironmentAppearance, to root: Entity) {
        let authored = resolvedAuthoredLighting(in: root)
        let brightness = max(0, appearance.brightness)
        modifyMaterial(named: Self.skyDomeEntityName, in: root) {
            try? $0.setParameter(name: Self.skyGainParameter, value: .float(authored.skyGain * brightness))
        }
        if let light = root.findEntity(named: Self.softLightEntityName),
           var component = light.components[DirectionalLightComponent.self] {
            component.intensity = authored.lightIntensity * brightness
            light.components.set(component)
        }
    }

    public func update(_ screen: EnvironmentScreenState?, in root: Entity) {
        let authored = resolvedAuthoredLighting(in: root)
        audio.startIfNeeded()
        if let screen { root.alignDockingRegion(to: screen) }
        guard let source = root.findEntity(named: Self.materialSourceEntityName) else { return }
        let normalizedRight: SIMD2<Float>? = screen.flatMap {
            let h = SIMD2<Float>($0.right.x, $0.right.z)
            return simd_length(h) > 1e-4 ? simd_normalize(h) : nil
        }
        let signature = MaterialWriteSignature(
            hasScreen: screen != nil, center: screen?.center ?? .zero,
            halfWidth: screen?.halfWidth ?? 0, halfHeight: screen?.halfHeight ?? 0,
            right: normalizedRight,
            reflectionStrength: screen != nil ? authored.reflectionStrength : 0,
            areaLightStrength: screen != nil ? authored.areaLightStrength : 0,
            lightSpillGamma: screen?.lightSpillGamma ?? 1,
            videoTextureID: screen?.videoTexture.map(ObjectIdentifier.init)
        )
        guard lastMaterialWrite != signature || lastMaterialSource != ObjectIdentifier(source) else { return }
        modifyMaterial(on: source) { material in
            if let screen {
                for (name, val) in [
                    (Self.screenCenterXParameter, screen.center.x), (Self.screenCenterYParameter, screen.center.y),
                    (Self.screenCenterZParameter, screen.center.z), (Self.screenHalfWidthParameter, screen.halfWidth),
                    (Self.screenHalfHeightParameter, screen.halfHeight),
                    (Self.reflectionStrengthParameter, authored.reflectionStrength),
                    (Self.areaLightStrengthParameter, authored.areaLightStrength)
                ] { try? material.setParameter(name: name, value: .float(val)) }
                if material.parameterNames.contains(Self.lightSpillGammaParameter) {
                    try? material.setParameter(name: Self.lightSpillGammaParameter, value: .float(screen.lightSpillGamma))
                }
                if let normalizedRight {
                    try? material.setParameter(name: Self.screenRightXParameter, value: .float(normalizedRight.x))
                    try? material.setParameter(name: Self.screenRightZParameter, value: .float(normalizedRight.y))
                }
                if let texture = screen.videoTexture {
                    try? material.setParameter(name: Self.videoTextureParameter, value: .textureResource(texture))
                }
            } else {
                try? material.setParameter(name: Self.reflectionStrengthParameter, value: .float(0))
                try? material.setParameter(name: Self.areaLightStrengthParameter, value: .float(0))
                if material.parameterNames.contains(Self.lightSpillGammaParameter) {
                    try? material.setParameter(name: Self.lightSpillGammaParameter, value: .float(1))
                }
            }
        }
        lastMaterialWrite = signature
        lastMaterialSource = ObjectIdentifier(source)
    }

    public func setVideoPlaying(_ isPlaying: Bool, in root: Entity) { audio.setVideoPlaying(isPlaying) }

    public func prepareForReuse(in root: Entity) {
        audio.stop()
        for name in [OceanProbeSystem.surfaceName, RuntimeEnvironmentLighting.lightEntityName] {
            while let entity = root.findEntity(named: name) { entity.removeFromParent() }
        }
        lastMaterialWrite = nil
        lastMaterialSource = nil
        modifyMaterial(named: Self.materialSourceEntityName, in: root) {
            try? $0.setParameter(name: Self.reflectionStrengthParameter, value: .float(0))
            try? $0.setParameter(name: Self.areaLightStrengthParameter, value: .float(0))
            if $0.parameterNames.contains(Self.lightSpillGammaParameter) {
                try? $0.setParameter(name: Self.lightSpillGammaParameter, value: .float(1))
            }
        }
    }

    public func prewarmRuntimeAsync(in root: Entity) async {
        guard let sky = root.findEntity(named: Self.skyDomeEntityName)?
            .components[ModelComponent.self]?.materials.first as? ShaderGraphMaterial else { return }
        await RuntimeEnvironmentLighting.prewarmAsync(sky: SkyAppearance(material: sky))
    }

    private func resolvedAuthoredLighting(in root: Entity) -> AuthoredLighting {
        if let authoredLighting { return authoredLighting }
        let captured = captureAuthoredLighting(in: root)
        authoredLighting = captured
        return captured
    }

    private func modifyMaterial(named name: String, in root: Entity, edit: (inout ShaderGraphMaterial) -> Void) {
        if let entity = root.findEntity(named: name) { modifyMaterial(on: entity, edit: edit) }
    }

    private func modifyMaterial(on entity: Entity, edit: (inout ShaderGraphMaterial) -> Void) {
        guard var model = entity.components[ModelComponent.self],
              var material = model.materials.first as? ShaderGraphMaterial else { return }
        edit(&material)
        model.materials[0] = material
        entity.components.set(model)
    }

    private func captureAuthoredLighting(in root: Entity) -> AuthoredLighting {
        var lighting = AuthoredLighting()
        if let sky = root.findEntity(named: Self.skyDomeEntityName)?.components[ModelComponent.self]?.materials.first as? ShaderGraphMaterial,
           case .float(let gain)? = sky.getParameter(name: Self.skyGainParameter) { lighting.skyGain = gain }
        if let component = root.findEntity(named: Self.softLightEntityName)?.components[DirectionalLightComponent.self] {
            lighting.lightIntensity = component.intensity
        }
        if let material = root.findEntity(named: Self.materialSourceEntityName)?.components[ModelComponent.self]?.materials.first as? ShaderGraphMaterial {
            if case .float(let s)? = material.getParameter(name: Self.reflectionStrengthParameter) { lighting.reflectionStrength = s }
            if case .float(let s)? = material.getParameter(name: Self.areaLightStrengthParameter) { lighting.areaLightStrength = s }
        }
        return lighting
    }
}
