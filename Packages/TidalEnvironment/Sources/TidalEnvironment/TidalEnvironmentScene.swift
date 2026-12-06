import EnvironmentSceneContract
import Foundation
import OSLog
import RealityKit
import simd

public final class TidalEnvironmentScene: EnvironmentScene {
    public nonisolated static let descriptor = EnvironmentSceneDescriptor(
        identifier: "tidal",
        geometry: EnvironmentSceneGeometry(
            defaultDistanceMeters: 14.450059,
            distanceRangeMeters: 14.450059...14.450059,
            defaultScreenHeightMeters: 8,
            screenHeightRangeMeters: 8...8,
            viewerHeightRangeMeters: 0...0
        ),
        supportsDarkAppearance: true,
        videoReflectionSource: .dockingRegion,
        surroundingsLighting: EnvironmentSurroundingsLighting(
            lightTint: EnvironmentSurroundingsTint(red: 0.349, green: 0.291, blue: 0.247),
            darkTint: EnvironmentSurroundingsTint(red: 0.155, green: 0.159, blue: 0.187)
        )
    )

    private static let textureNames = [
        "FloorPlane_color": "floor-dark",
        "WallLeftPlane_color": "wall-left-dark",
        "RecessPlane_color": "recess-dark"
    ]

    private let logger = Logger(subsystem: "com.xiongzhipeng.Enchron", category: "TidalEnvironment")
    public private(set) var restPose: EnvironmentScreenRestPose?
    public var descriptor: EnvironmentSceneDescriptor { Self.descriptor }

    public init() {}

    public static func prewarmBackground() {
        guard let parameterURL = Bundle.module.url(forResource: "dark-parameters", withExtension: "bin") else {
            return
        }
        TidalDarkMaterial.prewarmProgram(parameterURL: parameterURL)
    }

    public static func waitForBackgroundPrewarm() async throws {
        guard let parameterURL = Bundle.module.url(forResource: "dark-parameters", withExtension: "bin") else {
            throw EnvironmentSceneLoadingError.resourceMissing("dark-parameters")
        }
        _ = try await TidalDarkMaterial.preparedMaterial(parameterURL: parameterURL)
    }

    public static func evictBackgroundCache() {
        TidalDarkMaterial.clearCache()
    }

    public func load() async throws -> Entity {
        let started = ContinuousClock.now
        guard let sceneURL = Bundle.module.url(forResource: "tidal", withExtension: "reality") else {
            throw EnvironmentSceneLoadingError.resourceMissing("tidal")
        }
        guard let parameterURL = Bundle.module.url(forResource: "dark-parameters", withExtension: "bin") else {
            throw EnvironmentSceneLoadingError.resourceMissing("dark-parameters")
        }
        TidalDarkMaterial.prewarmProgram(parameterURL: parameterURL)
        var textureURLs: [(parameter: String, url: URL)] = []
        for (parameter, name) in Self.textureNames {
            guard let url = Bundle.module.url(forResource: name, withExtension: "ktx") else {
                throw EnvironmentSceneLoadingError.resourceMissing(name)
            }
            textureURLs.append((parameter, url))
        }
        let darkTexturesTask = Task {
            try await withThrowingTaskGroup(of: (String, TextureResource).self) { group in
                for (parameter, url) in textureURLs {
                    group.addTask {
                        let texture = try await TextureResource(contentsOf: url, options: .init(semantic: .color))
                        return (parameter, texture)
                    }
                }
                var loaded: [String: TextureResource] = [:]
                for try await (parameter, texture) in group {
                    loaded[parameter] = texture
                }
                return loaded
            }
        }
        defer { darkTexturesTask.cancel() }
        let root = try await Entity(contentsOf: sceneURL)
        root.position.y += TidalScenePlacement.rootHeight
        for (name, offset) in TidalScenePlacement.debrisOffsets {
            guard let entity = root.findEntity(named: name) else {
                throw EnvironmentSceneLoadingError.entityMissing(name)
            }
            entity.setPosition(entity.position(relativeTo: root) + offset, relativeTo: root)
        }
        logger.notice("load stage=entities elapsed=\(String(describing: started.duration(to: .now)), privacy: .public)")
        try Task.checkCancellation()
        let darkTextures = try await darkTexturesTask.value
        try Task.checkCancellation()
        logger.notice("load stage=water elapsed=\(String(describing: started.duration(to: .now)), privacy: .public)")
        guard var pose = EnvironmentScreenRestPose.dockingRegion(
            in: root, screenHeight: Float(Self.descriptor.geometry.defaultScreenHeightMeters)
        ) else {
            throw EnvironmentSceneLoadingError.entityMissing(EnvironmentSceneEntityName.dockingRegion)
        }
        pose.center.y += 0.65
        pose.center.z -= TidalScenePlacement.screenRecess
        let darkTemplate = try await TidalDarkMaterial.preparedMaterial(parameterURL: parameterURL)
        try Task.checkCancellation()
        logger.notice("load stage=program elapsed=\(String(describing: started.duration(to: .now)), privacy: .public)")
        let runtime = try await TidalEnvironmentRuntime.make(
            root: root,
            template: darkTemplate,
            darkTextures: darkTextures
        )
        try Task.checkCancellation()
        TidalMotionSystem.registerSystem()
        root.components.set(TidalRuntimeComponent(runtime: runtime))
        root.disableEnvironmentPreviewScreen()
        update(nil, in: root)
        restPose = pose
        return root
    }

    public func apply(_ appearance: EnvironmentAppearance, to root: Entity) {
        root.components[TidalRuntimeComponent.self]?.runtime.request(appearance)
    }

    public func update(_ screen: EnvironmentScreenState?, in root: Entity) {
        if let screen { root.alignDockingRegion(to: screen) }
        root.components[TidalRuntimeComponent.self]?.runtime.updateScreen(screen, in: root)
    }

    public func advance(_ deltaTime: TimeInterval, in root: Entity) {
        root.components[TidalRuntimeComponent.self]?.runtime.advance(by: deltaTime)
    }

    public func prepareForReuse(in root: Entity) {
        root.components[TidalRuntimeComponent.self]?.runtime.prepareForReuse(in: root)
    }
}
