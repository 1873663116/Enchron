import EnvironmentSceneContract
import Foundation
import OceanEnvironment
import QuietRoomEnvironment
import RealityKit
import TidalEnvironment

public nonisolated enum SpatialSceneDomain {}

nonisolated extension SpatialSceneDomain {
    public enum CinemaEnvironment: String, Sendable, CaseIterable, Codable {
        case quietRoom = "quiet-room"
        case ocean
        case tidal

        public static let cardEnvironments: [Self] = [.ocean, .tidal]
        public static let defaultCardEnvironment: Self = .tidal

        public var isCardEnvironment: Bool {
            self != .quietRoom
        }

        public var supportsDarkAppearance: Bool {
            self != .quietRoom
        }

        public var displayName: String {
            switch self {
            case .quietRoom: "Quiet Room"
            case .ocean: "Ocean"
            case .tidal: "Tidal"
            }
        }
    }

    public enum EnvironmentEffect: String, Sendable, CaseIterable, Codable {
        case light
        case dark

        public static let inactiveFallback: Self = .light

        public var displayName: String {
            switch self {
            case .light: "Light Mode"
            case .dark: "Dark Mode"
            }
        }

        public var appearance: EnvironmentSceneContract.EnvironmentAppearance {
            switch self {
            case .light: .light
            case .dark: .dark
            }
        }
    }

}

public nonisolated enum EnvironmentSceneMapping {
    public static let fallbackDescriptor = EnvironmentSceneDescriptor(
        identifier: "fallback",
        geometry: EnvironmentSceneGeometry(
            defaultDistanceMeters: 12,
            defaultScreenHeightMeters: 8,
            screenHeightRangeMeters: 8...8
        ),
        supportsDarkAppearance: true
    )

    public static func descriptor(
        for environment: SpatialSceneDomain.CinemaEnvironment
    ) -> EnvironmentSceneDescriptor {
        switch environment {
        case .quietRoom: QuietRoomEnvironmentScene.descriptor
        case .ocean: OceanEnvironmentScene.descriptor
        case .tidal: TidalEnvironmentScene.descriptor
        }
    }

    public static func geometry(
        for environment: SpatialSceneDomain.CinemaEnvironment
    ) -> EnvironmentSceneGeometry {
        descriptor(for: environment).geometry
    }

    public static func defaultScreenHeightMeters(forEnvironmentID environmentID: String) -> Double {
        guard let environment = SpatialSceneDomain.CinemaEnvironment(rawValue: environmentID) else {
            return fallbackDescriptor.geometry.defaultScreenHeightMeters
        }
        return geometry(for: environment).defaultScreenHeightMeters
    }

    @MainActor private static var scenes: [SpatialSceneDomain.CinemaEnvironment: any EnvironmentScene] = [:]
    @MainActor private static var preparedEntities: [SpatialSceneDomain.CinemaEnvironment: Entity] = [:]
    @MainActor private static var prefetchTasks: [SpatialSceneDomain.CinemaEnvironment: Task<Entity, Error>] = [:]
    @MainActor private static var prefetchOwners: [SpatialSceneDomain.CinemaEnvironment: Set<EnvironmentPrefetchOwner>] = [:]
    @MainActor private static var prefetchStarted: [SpatialSceneDomain.CinemaEnvironment: ContinuousClock.Instant] = [:]
    @MainActor private static var prefetchGeneration: [SpatialSceneDomain.CinemaEnvironment: UInt64] = [:]
    @MainActor private static var prefetchQueueTask: Task<Void, Never>?

    @MainActor
    public static func prefetch(
        _ environments: [SpatialSceneDomain.CinemaEnvironment],
        owner: EnvironmentPrefetchOwner
    ) {
        let requested = Set(environments)
        for environment in SpatialSceneDomain.CinemaEnvironment.allCases
        where !requested.contains(environment) {
            guard var owners = prefetchOwners[environment], owners.remove(owner) != nil else {
                continue
            }
            guard owners.isEmpty else {
                prefetchOwners[environment] = owners
                continue
            }
            prefetchGeneration[environment] = (prefetchGeneration[environment] ?? 0) &+ 1
            prefetchOwners[environment] = nil
            prefetchTasks[environment]?.cancel()
            prefetchTasks[environment] = nil
            preparedEntities[environment] = nil
            prefetchStarted[environment] = nil
            scenes[environment] = nil
        }
        for environment in requested {
            startPrefetch(for: environment, owner: owner)
        }
    }

    @MainActor
    public static func prewarmCardEnvironmentsInBackground() {
        TidalEnvironmentScene.prewarmBackground()
        OceanEnvironmentScene.prewarmBackground()
    }

    @MainActor
    public static func prefetchCardEnvironments(
        prioritizing primary: SpatialSceneDomain.CinemaEnvironment,
        owner: EnvironmentPrefetchOwner = .app
    ) {
        let primaryCard = primary.isCardEnvironment ? primary : .defaultCardEnvironment
        let ordered = [primaryCard] + SpatialSceneDomain.CinemaEnvironment.cardEnvironments.filter {
            $0 != primaryCard
        }
        for environment in ordered {
            prefetchOwners[environment, default: []].insert(owner)
        }
        startPrefetch(for: primaryCard, owner: owner)
        prefetchQueueTask?.cancel()
        prefetchQueueTask = Task { @MainActor in
            for environment in ordered {
                guard Task.isCancelled == false else { return }
                if preparedEntities[environment] != nil {
                    continue
                }
                startPrefetch(for: environment, owner: owner)
                if let task = prefetchTasks[environment] {
                    _ = try? await task.value
                }
            }
        }
    }

    @MainActor
    public static func isPrepared(
        for environment: SpatialSceneDomain.CinemaEnvironment
    ) -> Bool {
        preparedEntities[environment] != nil
    }

    @MainActor
    public static func waitForPrefetch(
        for environment: SpatialSceneDomain.CinemaEnvironment
    ) async throws {
        if preparedEntities[environment] != nil {
            return
        }
        guard let task = prefetchTasks[environment] else { return }
        let generation = prefetchGeneration[environment]
        do {
            _ = try await task.value
        } catch {
            if prefetchGeneration[environment] == generation {
                prefetchGeneration[environment] = (generation ?? 0) &+ 1
                prefetchTasks[environment] = nil
                prefetchOwners[environment] = nil
                preparedEntities[environment] = nil
                prefetchStarted[environment] = nil
                scenes[environment] = nil
            }
            throw error
        }
    }

    @MainActor
    public static func takeReadyPrepared(
        for environment: SpatialSceneDomain.CinemaEnvironment
    ) -> (entity: Entity, scene: any EnvironmentScene)? {
        guard let entity = preparedEntities.removeValue(forKey: environment) else {
            return nil
        }
        let scene = scene(for: environment)
        prefetchGeneration[environment] = (prefetchGeneration[environment] ?? 0) &+ 1
        prefetchTasks[environment] = nil
        prefetchOwners[environment] = nil
        prefetchStarted[environment] = nil
        return (entity, scene)
    }

    @MainActor
    public static func takePrefetch(
        for environment: SpatialSceneDomain.CinemaEnvironment
    ) -> Task<Entity, Error>? {
        prefetchGeneration[environment] = (prefetchGeneration[environment] ?? 0) &+ 1
        let ready = preparedEntities.removeValue(forKey: environment)
        let task = prefetchTasks.removeValue(forKey: environment)
        prefetchOwners[environment] = nil
        prefetchStarted[environment] = nil
        if let task {
            return task
        }
        if let ready {
            return Task { @MainActor in ready }
        }
        return nil
    }

    @MainActor
    public static func returnPrepared(
        _ entity: Entity,
        scene: any EnvironmentScene,
        for environment: SpatialSceneDomain.CinemaEnvironment,
        owner: EnvironmentPrefetchOwner = .app
    ) {
        guard preparedEntities[environment] == nil,
              prefetchTasks[environment] == nil else {
            return
        }
        entity.removeFromParent()
        scene.prepareForReuse(in: entity)
        prefetchGeneration[environment] = (prefetchGeneration[environment] ?? 0) &+ 1
        scenes[environment] = scene
        preparedEntities[environment] = entity
        prefetchOwners[environment, default: []].insert(owner)
        prefetchStarted[environment] = nil
    }

    @MainActor
    public static func evict(
        _ environment: SpatialSceneDomain.CinemaEnvironment
    ) {
        prefetchGeneration[environment] = (prefetchGeneration[environment] ?? 0) &+ 1
        prefetchTasks.removeValue(forKey: environment)?.cancel()
        preparedEntities[environment] = nil
        prefetchOwners[environment] = nil
        prefetchStarted[environment] = nil
        scenes[environment] = nil
    }

    @MainActor
    public static func evictAll() {
        prefetchQueueTask?.cancel()
        prefetchQueueTask = nil
        for environment in SpatialSceneDomain.CinemaEnvironment.allCases {
            evict(environment)
        }
        TidalEnvironmentScene.evictBackgroundCache()
    }

    @MainActor
    public static func prefetchStartedInstant(
        for environment: SpatialSceneDomain.CinemaEnvironment
    ) -> ContinuousClock.Instant? {
        prefetchStarted[environment]
    }

    @MainActor
    public static func scene(
        for environment: SpatialSceneDomain.CinemaEnvironment
    ) -> any EnvironmentScene {
        if let existing = scenes[environment] {
            return existing
        }
        let scene: any EnvironmentScene = switch environment {
        case .quietRoom: QuietRoomEnvironmentScene()
        case .ocean: OceanEnvironmentScene()
        case .tidal: TidalEnvironmentScene()
        }
        scenes[environment] = scene
        return scene
    }

    @MainActor
    private static func startPrefetch(
        for environment: SpatialSceneDomain.CinemaEnvironment,
        owner: EnvironmentPrefetchOwner
    ) {
        prefetchOwners[environment, default: []].insert(owner)
        guard preparedEntities[environment] == nil,
              prefetchTasks[environment] == nil else {
            return
        }
        let scene = scene(for: environment)
        let generation = (prefetchGeneration[environment] ?? 0) &+ 1
        prefetchGeneration[environment] = generation
        prefetchStarted[environment] = ContinuousClock().now
        prefetchTasks[environment] = Task { @MainActor in
            let root = try await scene.load()
            if let ocean = scene as? OceanEnvironmentScene {
                await ocean.prewarmRuntimeAsync(in: root)
            }
            try Task.checkCancellation()
            if prefetchGeneration[environment] == generation {
                preparedEntities[environment] = root
            }
            return root
        }
    }
}

public struct EnvironmentPrefetchOwner: Hashable, Sendable, CustomStringConvertible {
    public let name: String

    public init(_ name: String) {
        self.name = name
    }

    public var description: String { name }

    public static let app = EnvironmentPrefetchOwner("app")
    public static let views = EnvironmentPrefetchOwner("views")
    public static let session = EnvironmentPrefetchOwner("session")
}

public nonisolated enum ImmersiveSurroundingsEffect: Equatable, Sendable {
    case none
    case ultraDark
    case colorMultiply(EnvironmentSurroundingsTint)
}

public enum ImmersiveSurroundingsEffectPolicy {
    public static func resolve(
        presentation: PlaybackPresentation,
        environmentContext: EnvironmentContext,
        transition: PlaybackPresentationTransition? = nil,
        sourceRendererMayRelease: Bool = false,
        playbackDimmingEnabled: Bool
    ) -> ImmersiveSurroundingsEffect {
        let effectivePresentation: PlaybackPresentation
        let effectiveEnvironment: EnvironmentContext
        if let transition {
            if transition.previousPresentation.usesImmersiveSpace,
               transition.targetPresentation.usesMainWindow,
               sourceRendererMayRelease == false {
                effectivePresentation = transition.previousPresentation
                effectiveEnvironment = transition.previousEnvironment
            } else {
                effectivePresentation = transition.targetPresentation
                effectiveEnvironment = transition.targetEnvironment
            }
        } else {
            effectivePresentation = presentation
            effectiveEnvironment = environmentContext
        }

        if let environment = effectiveEnvironment.environment {
            let descriptor = EnvironmentSceneMapping.descriptor(for: environment)
            let appearance: EnvironmentAppearance = if descriptor.supportsDarkAppearance {
                (effectiveEnvironment.effect ?? .inactiveFallback).appearance
            } else {
                .light
            }
            let dimsForPlayback = playbackDimmingEnabled && effectivePresentation.usesImmersiveSpace
            if let lighting = descriptor.surroundingsLighting {
                return .colorMultiply(
                    lighting.tint(for: appearance, dimmedForPlayback: dimsForPlayback)
                )
            }
            return dimsForPlayback ? .ultraDark : .none
        }

        if effectivePresentation == .panorama {
            return playbackDimmingEnabled ? .ultraDark : .none
        }

        return .none
    }
}
