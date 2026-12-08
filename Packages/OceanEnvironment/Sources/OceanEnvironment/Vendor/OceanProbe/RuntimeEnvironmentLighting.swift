import Foundation
import RealityKit

enum RuntimeEnvironmentLightingError: LocalizedError {
    case environmentImageUnavailable

    var errorDescription: String? {
        switch self {
        case .environmentImageUnavailable:
            "The procedural sky environment image could not be created."
        }
    }
}

@MainActor
enum RuntimeEnvironmentLighting {
    static let lightEntityName = "OceanEnvironmentLight"
    static let environmentName = "OceanProceduralSky"
    private static let maximumCachedEnvironments = 8

    private struct AppliedState {
        weak var oceanEntity: Entity?
        weak var surface: Entity?
        weak var light: Entity?
        var appearance: SkyAppearance
        var intensityExponent: Float
    }

    private struct PendingTarget {
        weak var oceanEntity: Entity?
        weak var surface: Entity?
        var sky: SkyAppearance
        var intensityExponent: Float
    }

    private static var cachedEnvironments: [SkyAppearance: EnvironmentResource] = [:]
    private static var cachedOrder: [SkyAppearance] = []
    private static var appliedState: AppliedState?
    private static var pendingSky: SkyAppearance?
    private static var pendingTask: Task<Void, Never>?
    private static var pendingTarget: PendingTarget?

    private(set) static var componentWriteCount: Int = 0
    private(set) static var lightLookupCount: Int = 0
    private(set) static var asyncGenerationCount: Int = 0

    static var appliedAppearance: SkyAppearance? {
        appliedState?.appearance
    }

    struct SynchronizationResult {
        let rebuiltEnvironment: Bool
        let createdLight: Bool
        let changedIntensity: Bool
        let didWriteComponents: Bool
        let scheduledAsyncRebuild: Bool
        let light: Entity?

        init(
            rebuiltEnvironment: Bool,
            createdLight: Bool,
            changedIntensity: Bool,
            didWriteComponents: Bool = false,
            scheduledAsyncRebuild: Bool = false,
            light: Entity? = nil
        ) {
            self.rebuiltEnvironment = rebuiltEnvironment
            self.createdLight = createdLight
            self.changedIntensity = changedIntensity
            self.didWriteComponents = didWriteComponents
            self.scheduledAsyncRebuild = scheduledAsyncRebuild
            self.light = light
        }
    }

    static func configure(applicationResourceBundle: Bundle) {}

    static func resetMetrics() {
        componentWriteCount = 0
        lightLookupCount = 0
        asyncGenerationCount = 0
    }

    static func clearCache() {
        pendingTask?.cancel()
        pendingTask = nil
        pendingSky = nil
        pendingTarget = nil
        appliedState = nil
        cachedEnvironments.removeAll()
        cachedOrder.removeAll()
        resetMetrics()
    }

    static func waitForPendingGeneration() async {
        while let task = pendingTask {
            await task.value
        }
    }

    static func cancelPendingTarget(for root: Entity) {
        if let targetOcean = pendingTarget?.oceanEntity,
           isDescendant(targetOcean, of: root)
        {
            pendingTask?.cancel()
            pendingTask = nil
            pendingSky = nil
            pendingTarget = nil
        }
        if let appliedOcean = appliedState?.oceanEntity,
           isDescendant(appliedOcean, of: root)
        {
            appliedState = nil
        }
    }

    static func prewarm(sky: SkyAppearance) {
        guard cachedEnvironments[sky] == nil else { return }
        _ = try? synchronousEnvironmentResource(for: sky)
    }

    static func prewarmAsync(sky: SkyAppearance) async {
        if cachedEnvironments[sky] != nil {
            return
        }
        let image = await Task.detached(priority: .utility) {
            sky.makeEquirectangularImage()
        }.value
        guard let image else { return }
        if cachedEnvironments[sky] != nil {
            return
        }
        if let environment = try? await EnvironmentResource(
            equirectangular: image,
            withName: environmentName
        ) {
            storeCachedEnvironment(environment, for: sky)
        }
    }

    static func synchronize(
        surface: Entity,
        to oceanEntity: Entity,
        sky: SkyAppearance,
        intensityExponent: Float,
        cachedLight: Entity? = nil
    ) throws -> SynchronizationResult {
        if let applied = appliedState,
           applied.oceanEntity === oceanEntity,
           applied.surface === surface,
           let light = applied.light,
           light.parent === oceanEntity,
           applied.appearance == sky,
           applied.intensityExponent == intensityExponent,
           surface.components.has(ImageBasedLightReceiverComponent.self)
        {
            if pendingSky != nil, pendingSky != sky {
                pendingTask?.cancel()
                pendingTask = nil
                pendingSky = nil
                pendingTarget = nil
            }
            return SynchronizationResult(
                rebuiltEnvironment: false,
                createdLight: false,
                changedIntensity: false,
                didWriteComponents: false,
                scheduledAsyncRebuild: false,
                light: light
            )
        }

        if let environment = cachedEnvironments[sky] {
            if pendingSky != nil, pendingSky != sky {
                pendingTask?.cancel()
                pendingTask = nil
                pendingSky = nil
            }
            pendingTarget = nil
            return applyEnvironment(
                environment,
                sky: sky,
                surface: surface,
                to: oceanEntity,
                intensityExponent: intensityExponent,
                cachedLight: cachedLight
            )
        }

        pendingTarget = PendingTarget(
            oceanEntity: oceanEntity,
            surface: surface,
            sky: sky,
            intensityExponent: intensityExponent
        )

        let existingLight = resolvedCachedLight(
            cachedLight: cachedLight,
            oceanEntity: oceanEntity
        )
        var changedIntensity = false
        var didWrite = false
        if let existingLight,
           var component = existingLight.components[ImageBasedLightComponent.self],
           component.intensityExponent != intensityExponent
        {
            component.intensityExponent = intensityExponent
            existingLight.components.set(component)
            componentWriteCount += 1
            changedIntensity = true
            didWrite = true
            if var applied = appliedState, applied.light === existingLight {
                applied.intensityExponent = intensityExponent
                appliedState = applied
            }
        }

        if pendingSky == sky {
            return SynchronizationResult(
                rebuiltEnvironment: false,
                createdLight: false,
                changedIntensity: changedIntensity,
                didWriteComponents: didWrite,
                scheduledAsyncRebuild: false,
                light: existingLight
            )
        }

        pendingTask?.cancel()
        pendingSky = sky
        asyncGenerationCount += 1
        pendingTask = Task { @MainActor in
            let image = await Task.detached(priority: .userInitiated) {
                sky.makeEquirectangularImage()
            }.value
            guard !Task.isCancelled, let image else {
                if pendingSky == sky {
                    pendingSky = nil
                    pendingTask = nil
                }
                return
            }
            let environment = try? await EnvironmentResource(
                equirectangular: image,
                withName: environmentName
            )
            guard !Task.isCancelled, let environment else {
                if pendingSky == sky {
                    pendingSky = nil
                    pendingTask = nil
                }
                return
            }
            storeCachedEnvironment(environment, for: sky)
            if pendingSky == sky {
                pendingSky = nil
                pendingTask = nil
            }
            if let target = pendingTarget,
               target.sky == sky,
               let targetOcean = target.oceanEntity,
               let targetSurface = target.surface
            {
                pendingTarget = nil
                _ = applyEnvironment(
                    environment,
                    sky: sky,
                    surface: targetSurface,
                    to: targetOcean,
                    intensityExponent: target.intensityExponent,
                    cachedLight: nil
                )
            }
        }

        return SynchronizationResult(
            rebuiltEnvironment: false,
            createdLight: false,
            changedIntensity: changedIntensity,
            didWriteComponents: didWrite,
            scheduledAsyncRebuild: true,
            light: existingLight
        )
    }

    private static func applyEnvironment(
        _ environment: EnvironmentResource,
        sky: SkyAppearance,
        surface: Entity,
        to oceanEntity: Entity,
        intensityExponent: Float,
        cachedLight: Entity?
    ) -> SynchronizationResult {
        let light: Entity
        let createdLight: Bool
        if let existing = resolvedCachedLight(cachedLight: cachedLight, oceanEntity: oceanEntity) {
            light = existing
            createdLight = false
        } else {
            lightLookupCount += 1
            if let existing = oceanEntity.findEntity(named: lightEntityName) {
                light = existing
                createdLight = false
            } else {
                light = Entity()
                light.name = lightEntityName
                oceanEntity.addChild(light)
                createdLight = true
            }
        }

        let previousApplied = appliedState
        let rebuiltEnvironment = createdLight
            || previousApplied?.light !== light
            || previousApplied?.appearance != sky
        let existingComponent = light.components[ImageBasedLightComponent.self]
        let changedIntensity = existingComponent.map {
            $0.intensityExponent != intensityExponent
        } ?? false
        let needsLightWrite = createdLight
            || rebuiltEnvironment
            || changedIntensity
            || existingComponent == nil

        var didWrite = false
        if needsLightWrite {
            var lightComponent = existingComponent
                ?? ImageBasedLightComponent(source: .single(environment))
            lightComponent.source = .single(environment)
            lightComponent.intensityExponent = intensityExponent
            lightComponent.inheritsRotation = true
            light.components.set(lightComponent)
            componentWriteCount += 1
            didWrite = true
        }

        let receiverAttached = previousApplied?.surface === surface
            && previousApplied?.light === light
            && surface.components.has(ImageBasedLightReceiverComponent.self)
        if !receiverAttached {
            surface.components.set(
                ImageBasedLightReceiverComponent(imageBasedLight: light)
            )
            componentWriteCount += 1
            didWrite = true
        }

        appliedState = AppliedState(
            oceanEntity: oceanEntity,
            surface: surface,
            light: light,
            appearance: sky,
            intensityExponent: intensityExponent
        )

        return SynchronizationResult(
            rebuiltEnvironment: rebuiltEnvironment,
            createdLight: createdLight,
            changedIntensity: changedIntensity,
            didWriteComponents: didWrite,
            scheduledAsyncRebuild: false,
            light: light
        )
    }

    private static func resolvedCachedLight(
        cachedLight: Entity?,
        oceanEntity: Entity
    ) -> Entity? {
        if let cachedLight, cachedLight.parent === oceanEntity {
            return cachedLight
        }
        if let appliedLight = appliedState?.light,
           appliedLight.parent === oceanEntity
        {
            return appliedLight
        }
        return nil
    }

    private static func storeCachedEnvironment(
        _ environment: EnvironmentResource,
        for sky: SkyAppearance
    ) {
        if cachedEnvironments[sky] == nil {
            cachedOrder.append(sky)
            while cachedOrder.count > maximumCachedEnvironments {
                let evicted = cachedOrder.removeFirst()
                cachedEnvironments.removeValue(forKey: evicted)
            }
        }
        cachedEnvironments[sky] = environment
    }

    private static func synchronousEnvironmentResource(
        for sky: SkyAppearance
    ) throws -> EnvironmentResource {
        if let cached = cachedEnvironments[sky] {
            return cached
        }
        guard let image = sky.makeEquirectangularImage() else {
            throw RuntimeEnvironmentLightingError.environmentImageUnavailable
        }
        let environment = try EnvironmentResource(
            equirectangular: image,
            withName: environmentName
        )
        storeCachedEnvironment(environment, for: sky)
        return environment
    }

    private static func isDescendant(_ candidate: Entity, of ancestor: Entity) -> Bool {
        var current: Entity? = candidate
        while let node = current {
            if node === ancestor { return true }
            current = node.parent
        }
        return false
    }
}
