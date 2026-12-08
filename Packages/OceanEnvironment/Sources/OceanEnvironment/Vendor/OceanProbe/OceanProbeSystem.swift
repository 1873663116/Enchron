import OSLog
import RealityKit

struct SimulationTickOffer: Equatable {
    let sequence: UInt64
    let sampleTime: Float
}

struct SimulationClock {
    static let targetTicksPerSecond: Double = 45
    static let stepInterval: Double = 1.0 / targetTicksPerSecond
    private static let cadenceTolerance: Double = 1e-4

    private var pending: SimulationTickOffer?
    private var pendingSceneTime: Double = 0
    private var nextSequence: UInt64 = 0
    private var nextTickTime: Double?
    private let stepInterval: Double

    init(stepInterval: Double = SimulationClock.stepInterval) {
        self.stepInterval = stepInterval
    }

    mutating func offer(sceneTime: Float) -> SimulationTickOffer? {
        offer(sceneTime: Double(sceneTime))
    }

    mutating func offer(sceneTime: Double) -> SimulationTickOffer? {
        if let nextTickTime, sceneTime + Self.cadenceTolerance < nextTickTime {
            return nil
        }
        let offer = SimulationTickOffer(
            sequence: nextSequence,
            sampleTime: Float(sceneTime)
        )
        pending = offer
        pendingSceneTime = sceneTime
        return offer
    }

    mutating func commit(_ offer: SimulationTickOffer) {
        precondition(pending == offer)
        pending = nil
        nextSequence &+= 1
        if let currentNext = nextTickTime {
            let advanced = currentNext + stepInterval
            nextTickTime = (pendingSceneTime - advanced > stepInterval)
                ? pendingSceneTime + stepInterval
                : advanced
        } else {
            nextTickTime = pendingSceneTime + stepInterval
        }
    }

    mutating func suspend() {
        pending = nil
        nextTickTime = nil
    }
}

private struct SpectrumControlSnapshot: Equatable, Sendable {
    let windSpeed: Float
    let windDirectionDegrees: Float
    let windAlignment: Float
    let crossSeaAmount: Float
    let crossSeaAngleDegrees: Float
    let swellDirectionDegrees: Float
    let swellWavelength: Float
    let swellHeight: Float
    let swellSpread: Float
    let swellBandwidth: Float

    init(component: OceanProbeComponent, parameters: OceanProbeParameters) {
        windSpeed = parameters.windSpeed
        windDirectionDegrees = component.windDirectionDegrees
        windAlignment = parameters.windAlignment
        crossSeaAmount = parameters.crossSeaAmount
        crossSeaAngleDegrees = component.crossSeaAngleDegrees
        swellDirectionDegrees = component.swellDirectionDegrees
        swellWavelength = parameters.swellWavelength
        swellHeight = parameters.swellHeight
        swellSpread = component.swellSpread
        swellBandwidth = parameters.swellBandwidth
    }
}

private struct FoamControlSnapshot: Equatable, Sendable {
    let bias: Float
    let power: Float
    let amount: Float
    let decay: Float
    let sourceFreeRetentionPerSecond: Float

    init(parameters: OceanProbeParameters) {
        bias = parameters.foam.bias
        power = parameters.foam.power
        amount = parameters.foam.amount
        decay = parameters.foam.decay
        sourceFreeRetentionPerSecond = parameters.foam.sourceFreeRetentionPerSecond
    }
}

struct RuntimeDiagnosticsSummary: Equatable {
    let windowSeconds: Double
    let renderFramesPerSecond: Double
    let acceptedSimulationTicks: Int
    let acceptedTicksPerSecond: Double
    let simulationGPUMedianMilliseconds: Double?
    let presentationGPUMedianMilliseconds: Double?
}

struct RuntimeDiagnostics {
    static let windowSeconds: Double = 5

    private var isActive = false
    private var elapsedSeconds: Double = 0
    private var renderFrames = 0
    private var simulationGPUTimeMilliseconds: [Double] = []
    private var presentationGPUTimeMilliseconds: [Double] = []
    private var acceptedSimulationTicks = 0

    mutating func record(
        frameDeltaTime: Double,
        acceptedSimulationTick: Bool,
        completedSimulationGPUMilliseconds: Double?,
        completedPresentationGPUMilliseconds: Double?
    ) -> RuntimeDiagnosticsSummary? {
        isActive = true
        if frameDeltaTime.isFinite, frameDeltaTime > 0 {
            elapsedSeconds += frameDeltaTime
        }
        renderFrames += 1
        acceptedSimulationTicks += acceptedSimulationTick ? 1 : 0
        if let milliseconds = completedSimulationGPUMilliseconds,
           milliseconds.isFinite,
           milliseconds >= 0
        {
            simulationGPUTimeMilliseconds.append(milliseconds)
        }
        if let milliseconds = completedPresentationGPUMilliseconds,
           milliseconds.isFinite,
           milliseconds >= 0
        {
            presentationGPUTimeMilliseconds.append(milliseconds)
        }
        guard elapsedSeconds + 1e-9 >= Self.windowSeconds else {
            return nil
        }
        let summary = RuntimeDiagnosticsSummary(
            windowSeconds: elapsedSeconds,
            renderFramesPerSecond: Double(renderFrames) / elapsedSeconds,
            acceptedSimulationTicks: acceptedSimulationTicks,
            acceptedTicksPerSecond: Double(acceptedSimulationTicks)
                / elapsedSeconds,
            simulationGPUMedianMilliseconds: Self.optionalMedian(
                simulationGPUTimeMilliseconds
            ),
            presentationGPUMedianMilliseconds: Self.optionalMedian(
                presentationGPUTimeMilliseconds
            )
        )
        resetMeasurements()
        return summary
    }

    mutating func suspend() {
        isActive = false
        resetMeasurements()
    }

    private mutating func resetMeasurements() {
        elapsedSeconds = 0
        renderFrames = 0
        simulationGPUTimeMilliseconds.removeAll(keepingCapacity: true)
        presentationGPUTimeMilliseconds.removeAll(keepingCapacity: true)
        acceptedSimulationTicks = 0
    }

    private static func optionalMedian(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : median(values)
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[middle - 1] + sorted[middle]) * 0.5
            : sorted[middle]
    }
}

@MainActor
struct OceanProbeSystemState {
    private static let logger = Logger(
        subsystem: "dev.enchron.ocean-probe",
        category: "simulation"
    )

    private struct EntityCache {
        weak var owner: Entity?
        weak var surface: Entity?
        weak var materialSource: Entity?
        weak var skyDome: Entity?
        weak var light: Entity?
        var lastSyncedMaterialGeneration: UInt64?
        var lastSyncedSkyGeneration: UInt64?
        var lastSkyAppearance: SkyAppearance?
    }

    private var elapsedTime: Double = 0
    private var simulationClock = SimulationClock()
    private var renderer: OceanProbeRenderer?
    private var rendererCreationFailed = false
    private var parameterFailureReported = false
    private var environmentLightingFailureReported = false
    private var lastSpectrumControls: SpectrumControlSnapshot?
    private var lastFoamControls: FoamControlSnapshot?
    private var lastParameters: OceanProbeParameters?
    private var lastCalibration: SwellSpectrumCalibration?
    private var runtimeDiagnostics = RuntimeDiagnostics()
    private var primaryEntityID: ObjectIdentifier?
    private var primaryCache = EntityCache()
    private var overflowCaches: [ObjectIdentifier: EntityCache] = [:]

    private(set) var entityLookupCount = 0
    private(set) var appearanceSyncCount = 0
    private(set) var surfaceEnableWriteCount = 0
    private(set) var offeredTickCount = 0

    init() {}

    var hasPresentedFrame: Bool {
        renderer?.hasPresentedFrame ?? false
    }

    mutating func resetCounters() {
        entityLookupCount = 0
        appearanceSyncCount = 0
        surfaceEnableWriteCount = 0
        offeredTickCount = 0
    }

    mutating func advance(
        deltaTime: Double,
        entities: some Sequence<Entity>
    ) {
        elapsedTime += deltaTime
        for entity in entities {
            updateEntity(entity, deltaTime: deltaTime)
        }
    }

    mutating func step(entity: Entity, deltaTime: Double) {
        elapsedTime += deltaTime
        updateEntity(entity, deltaTime: deltaTime)
    }

    private mutating func updateEntity(_ entity: Entity, deltaTime: Double) {
        guard let component = entity.components[OceanProbeComponent.self] else {
            return
        }

        let entityID = ObjectIdentifier(entity)
        var cache = loadCache(for: entityID, entity: entity)
        defer { storeCache(cache, for: entityID) }

        guard component.isEnabled else {
            simulationClock.suspend()
            runtimeDiagnostics.suspend()
            renderer?.suspend(at: Float(elapsedTime))
            if let surface = existingSurface(for: entity, cache: &cache), surface.isEnabled {
                surface.isEnabled = false
                surfaceEnableWriteCount += 1
            }
            return
        }

        let parameters: OceanProbeParameters
        do {
            parameters = try OceanProbeParameters(
                component,
                resolution: OceanSimulationGrid.resolution
            )
        } catch {
            simulationClock.suspend()
            runtimeDiagnostics.suspend()
            renderer?.suspend(at: Float(elapsedTime))
            if !parameterFailureReported {
                parameterFailureReported = true
                Self.logger.error(
                    "Invalid ocean simulation parameters: \(error); length scales \(component.lengthScale0, privacy: .public), \(component.lengthScale1, privacy: .public), \(component.lengthScale2, privacy: .public), \(component.lengthScale3, privacy: .public)"
                )
            }
            if let surface = existingSurface(for: entity, cache: &cache), surface.isEnabled {
                surface.isEnabled = false
                surfaceEnableWriteCount += 1
            }
            return
        }
        parameterFailureReported = false

        let calibration: SwellSpectrumCalibration
        if lastParameters == parameters, let lastCalibration {
            calibration = lastCalibration
        } else {
            guard let ready = SwellSpectrumCalibrationCache.shared.readyValue(for: parameters) else {
                return
            }
            lastParameters = parameters
            lastCalibration = ready
            calibration = ready
        }

        let materialSource = resolveMaterialSource(for: entity, cache: &cache)

        let activeRenderer: OceanProbeRenderer
        if let renderer {
            activeRenderer = renderer
        } else {
            guard let materialSource,
                  let material = Self.shaderGraphMaterial(on: materialSource)
            else {
                Self.logger.error(
                    "Missing ShaderGraph material on \(OceanProbeSystem.materialSourceName, privacy: .public)"
                )
                return
            }
            guard let newRenderer = makeRenderer(material: material) else {
                return
            }
            renderer = newRenderer
            activeRenderer = newRenderer
            cache.lastSyncedMaterialGeneration =
                materialSource.components[OceanMaterialRevisionComponent.self]?.generation
        }

        let surface: Entity
        if let existing = existingSurface(for: entity, cache: &cache) {
            surface = existing
        } else {
            let attached = attachSurface(to: entity, renderer: activeRenderer)
            cache.surface = attached
            surface = attached
        }

        if surface.isEnabled != activeRenderer.hasPresentedFrame {
            surface.isEnabled = activeRenderer.hasPresentedFrame
            surfaceEnableWriteCount += 1
        }

        if let materialSource {
            let revision = materialSource.components[OceanMaterialRevisionComponent.self]
            let materialUnchanged = revision != nil
                && cache.lastSyncedMaterialGeneration == revision?.generation
            if !materialUnchanged, let material = Self.shaderGraphMaterial(on: materialSource) {
                do {
                    let changedNames = try activeRenderer.synchronizeAppearance(
                        from: material
                    )
                    appearanceSyncCount += 1
                    cache.lastSyncedMaterialGeneration = revision?.generation
                    if !changedNames.isEmpty {
                        Self.logger.notice(
                            "Hot-updated OceanWater parameters: \(changedNames.joined(separator: ", "), privacy: .public)"
                        )
                    }
                } catch {
                    Self.logger.error(
                        "OceanWater parameter synchronization failed: \(error)"
                    )
                }
            }
        }

        let sky = resolveSkyAppearance(near: entity, cache: &cache)

        do {
            let lighting = try RuntimeEnvironmentLighting.synchronize(
                surface: surface,
                to: entity,
                sky: sky,
                intensityExponent: parameters.iblIntensityExponent,
                cachedLight: cache.light
            )
            if let light = lighting.light {
                cache.light = light
            }
            if lighting.createdLight {
                Self.logger.notice(
                    "Runtime IBL attached from the procedural sky; intensity exponent \(parameters.iblIntensityExponent, privacy: .public)"
                )
            } else if lighting.rebuiltEnvironment {
                Self.logger.notice("Rebuilt the procedural sky environment")
            } else if lighting.changedIntensity {
                Self.logger.notice(
                    "Hot-updated IBL intensity exponent to \(parameters.iblIntensityExponent, privacy: .public)"
                )
            }
            environmentLightingFailureReported = false
        } catch {
            if !environmentLightingFailureReported {
                environmentLightingFailureReported = true
                Self.logger.error(
                    "Runtime IBL initialization failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        let spectrumControls = SpectrumControlSnapshot(
            component: component,
            parameters: parameters
        )
        let foamControls = FoamControlSnapshot(parameters: parameters)
        let spectrumChanged = lastSpectrumControls != spectrumControls
        let foamChanged = lastFoamControls != foamControls
        let isFirstControlsReport = lastSpectrumControls == nil
        lastSpectrumControls = spectrumControls
        lastFoamControls = foamControls
        if spectrumChanged || foamChanged {
            Task.detached(priority: .utility) {
                Self.reportControlActivation(
                    parameters: parameters,
                    calibration: calibration,
                    spectrum: spectrumControls,
                    foam: foamControls,
                    spectrumChanged: spectrumChanged,
                    foamChanged: foamChanged,
                    isFirstReport: isFirstControlsReport
                )
            }
        }

        do {
            let offeredTick = simulationClock.offer(sceneTime: elapsedTime)
            if offeredTick != nil {
                offeredTickCount += 1
            }
            let advance = try activeRenderer.advanceFrame(
                sceneTime: Float(elapsedTime),
                frameDeltaTime: Float(deltaTime),
                offeredTick: offeredTick,
                parameters: parameters,
                calibration: calibration
            )
            if advance.acceptedOfferedTick, let offeredTick {
                simulationClock.commit(offeredTick)
            }
            if let timing = runtimeDiagnostics.record(
                frameDeltaTime: deltaTime,
                acceptedSimulationTick: advance.acceptedOfferedTick,
                completedSimulationGPUMilliseconds:
                    advance.completedSimulationGPUTimeMilliseconds,
                completedPresentationGPUMilliseconds:
                    advance.completedPresentationGPUTimeMilliseconds
            ) {
                Self.logger.notice(
                    "Runtime diagnostic; render \(timing.renderFramesPerSecond, privacy: .public) fps; simulation \(timing.acceptedTicksPerSecond, privacy: .public) ticks/s (\(timing.acceptedSimulationTicks, privacy: .public) ticks / \(timing.windowSeconds, privacy: .public) s); simulation GPU median \(timing.simulationGPUMedianMilliseconds ?? -1, privacy: .public) ms; presentation GPU median \(timing.presentationGPUMedianMilliseconds ?? -1, privacy: .public) ms"
                )
            }
            if surface.isEnabled != activeRenderer.hasPresentedFrame {
                surface.isEnabled = activeRenderer.hasPresentedFrame
                surfaceEnableWriteCount += 1
            }
            for evidence in advance.evidence {
                if let firstFrame = evidence.firstFrame {
                    Self.logger.notice(
                        "First FFT ocean frame completed; global height range \(firstFrame.heightRange.lowerBound, privacy: .public) ... \(firstFrame.heightRange.upperBound, privacy: .public); peak-to-trough \(firstFrame.peakToTrough, privacy: .public); inner 24 m peak-to-trough \(firstFrame.innerPatchPeakToTrough, privacy: .public); significant wave height \(firstFrame.innerPatchSignificantWaveHeight, privacy: .public)"
                    )
                }
                if let foam = evidence.foam {
                    for (cascade, values) in foam.cascades.enumerated() {
                        Self.logger.notice(
                            "Published foam frame \(foam.frame, privacy: .public) cascade \(cascade, privacy: .public): range \(values.range.lowerBound, privacy: .public) ... \(values.range.upperBound, privacy: .public); mean \(values.mean, privacy: .public); coverage > 0.05 \(values.coverageAboveFivePercent, privacy: .public); coverage > 0.20 \(values.coverageAboveTwentyPercent, privacy: .public)"
                        )
                    }
                    Self.logger.notice(
                        "Published foam frame \(foam.frame, privacy: .public) independent-cascade material sum: range \(foam.combinedRange.lowerBound, privacy: .public) ... \(foam.combinedRange.upperBound, privacy: .public); mean \(foam.combinedMean, privacy: .public); total coverage > 0.05 \(foam.combinedCoverageAboveFivePercent, privacy: .public); total coverage > 0.20 \(foam.combinedCoverageAboveTwentyPercent, privacy: .public)"
                    )
                }
            }
        } catch {
            Self.logger.error("Metal probe update failed: \(error)")
        }
    }

    private mutating func loadCache(for id: ObjectIdentifier, entity: Entity) -> EntityCache {
        if primaryEntityID == id, primaryCache.owner === entity {
            return primaryCache
        }
        if primaryEntityID == nil || primaryCache.owner == nil {
            primaryEntityID = id
            primaryCache = EntityCache(owner: entity)
            return primaryCache
        }
        if let existing = overflowCaches[id], existing.owner === entity {
            return existing
        }
        overflowCaches = overflowCaches.filter { $0.value.owner != nil }
        return EntityCache(owner: entity)
    }

    private mutating func storeCache(_ cache: EntityCache, for id: ObjectIdentifier) {
        if primaryEntityID == id {
            primaryCache = cache
        } else {
            overflowCaches[id] = cache
        }
    }

    private mutating func existingSurface(
        for entity: Entity,
        cache: inout EntityCache
    ) -> Entity? {
        if let cached = cache.surface, cached.parent === entity {
            return cached
        }
        entityLookupCount += 1
        let found = entity.findEntity(named: OceanProbeSystem.surfaceName)
        cache.surface = found
        return found
    }

    private mutating func resolveMaterialSource(
        for entity: Entity,
        cache: inout EntityCache
    ) -> Entity? {
        if let cached = cache.materialSource, Self.isDescendant(cached, of: entity) {
            return cached
        }
        entityLookupCount += 1
        let found = entity.findEntity(named: OceanProbeSystem.materialSourceName)
        cache.materialSource = found
        cache.lastSyncedMaterialGeneration = nil
        return found
    }

    private mutating func resolveSkyAppearance(
        near entity: Entity,
        cache: inout EntityCache
    ) -> SkyAppearance {
        let skyDome: Entity?
        if let cached = cache.skyDome,
           Self.rootEntity(of: cached) === Self.rootEntity(of: entity)
        {
            skyDome = cached
        } else {
            let root = Self.rootEntity(of: entity)
            entityLookupCount += 1
            let found = root.findEntity(named: OceanProbeSystem.skyDomeName)
            cache.skyDome = found
            cache.lastSyncedSkyGeneration = nil
            cache.lastSkyAppearance = nil
            skyDome = found
        }

        if let skyDome,
           let revision = skyDome.components[OceanMaterialRevisionComponent.self]
        {
            if cache.lastSyncedSkyGeneration == revision.generation,
               let cachedSky = cache.lastSkyAppearance
            {
                return cachedSky
            }
            let sky = SkyAppearance(material: Self.shaderGraphMaterial(on: skyDome))
            cache.lastSyncedSkyGeneration = revision.generation
            cache.lastSkyAppearance = sky
            return sky
        }

        return SkyAppearance(material: skyDome.flatMap(Self.shaderGraphMaterial(on:)))
    }

    private static func shaderGraphMaterial(on entity: Entity) -> ShaderGraphMaterial? {
        entity.components[ModelComponent.self]?.materials.first as? ShaderGraphMaterial
    }

    private static func isDescendant(_ candidate: Entity, of ancestor: Entity) -> Bool {
        var current: Entity? = candidate
        while let node = current {
            if node === ancestor { return true }
            current = node.parent
        }
        return false
    }

    private static func rootEntity(of entity: Entity) -> Entity {
        var current = entity
        while let parent = current.parent {
            current = parent
        }
        return current
    }

    private mutating func makeRenderer(
        material: ShaderGraphMaterial
    ) -> OceanProbeRenderer? {
        guard !rendererCreationFailed else {
            return nil
        }

        do {
            let renderer = try OceanProbeRenderer(material: material)
            Self.logger.notice(
                "FFT ocean renderer initialized; four cascade fields bound through ShaderGraphMaterial"
            )
            return renderer
        } catch {
            rendererCreationFailed = true
            Self.logger.error("Metal probe renderer initialization failed: \(error)")
            return nil
        }
    }

    private func attachSurface(
        to entity: Entity,
        renderer: OceanProbeRenderer
    ) -> Entity {
        let surface = renderer.makeSurfaceEntity()
        entity.addChild(surface)
        Self.logger.info("Attached OceanProbeSurface")
        return surface
    }

    nonisolated private static func reportControlActivation(
        parameters: OceanProbeParameters,
        calibration: SwellSpectrumCalibration,
        spectrum: SpectrumControlSnapshot,
        foam: FoamControlSnapshot,
        spectrumChanged: Bool,
        foamChanged: Bool,
        isFirstReport: Bool
    ) {
        let logger = Logger(
            subsystem: "dev.enchron.ocean-probe",
            category: "simulation"
        )
        if spectrumChanged, !isFirstReport {
            logger.notice(
                "Hot-updated spectrum controls; wind speed \(spectrum.windSpeed, privacy: .public) m/s; wind direction \(spectrum.windDirectionDegrees, privacy: .public) degrees; wind alignment \(spectrum.windAlignment, privacy: .public); cross-sea amount \(spectrum.crossSeaAmount, privacy: .public); cross-sea angle \(spectrum.crossSeaAngleDegrees, privacy: .public) degrees; swell direction \(spectrum.swellDirectionDegrees, privacy: .public) degrees; swell wavelength \(spectrum.swellWavelength, privacy: .public) m; swell height \(spectrum.swellHeight, privacy: .public) m; swell spread \(spectrum.swellSpread, privacy: .public) degrees; swell bandwidth \(spectrum.swellBandwidth, privacy: .public); rebuilding spectrum"
            )
        } else if isFirstReport {
            logger.notice(
                "Ocean parameters active; wind speed \(parameters.windSpeed, privacy: .public) m/s; wind direction \(spectrum.windDirectionDegrees, privacy: .public) degrees; wind alignment \(spectrum.windAlignment, privacy: .public); cross-sea amount \(spectrum.crossSeaAmount, privacy: .public); cross-sea angle \(spectrum.crossSeaAngleDegrees, privacy: .public) degrees; swell direction \(spectrum.swellDirectionDegrees, privacy: .public) degrees; swell wavelength \(spectrum.swellWavelength, privacy: .public) m; swell height \(spectrum.swellHeight, privacy: .public) m; swell spread \(spectrum.swellSpread, privacy: .public) degrees; swell bandwidth \(spectrum.swellBandwidth, privacy: .public); IBL intensity exponent \(parameters.iblIntensityExponent, privacy: .public)"
            )
        }
        if spectrumChanged {
            let diagnostic = SwellSpectrumDiagnostic(parameters: parameters, calibration: calibration)
            logger.notice(
                "Swell spectrum diagnostic; requested direction \(spectrum.swellDirectionDegrees, privacy: .public) degrees; requested wavelength \(spectrum.swellWavelength, privacy: .public) m; peak wave number \(calibration.peakWaveNumber, privacy: .public) rad/m; cascade \(calibration.cascade ?? -1, privacy: .public); effective direction sigma \(calibration.effectiveDirectionalSigma * 180 / .pi, privacy: .public) degrees; effective angular-frequency sigma \(calibration.effectiveAngularFrequencySigma, privacy: .public) rad/s; centroid direction \(calibration.centroidDirectionRadians * 180 / .pi, privacy: .public) degrees; centroid wavelength \(calibration.centroidWavelength, privacy: .public) m; discrete variance \(calibration.discreteVariance, privacy: .public); dispersion angular frequency \(calibration.peakAngularFrequency, privacy: .public) rad/s; loop-quantized angular frequency \(diagnostic.quantizedAngularFrequency, privacy: .public) rad/s; repeat-time harmonic \(diagnostic.loopHarmonic, privacy: .public)"
            )
        }
        if foamChanged, !isFirstReport {
            logger.notice(
                "Hot-updated physical foam controls; bias \(foam.bias, privacy: .public); power \(foam.power, privacy: .public); add per nominal 60 Hz step \(foam.amount, privacy: .public); decay \(foam.decay, privacy: .public) per second; source-free one-second retention \(foam.sourceFreeRetentionPerSecond, privacy: .public)"
            )
        } else if isFirstReport {
            logger.notice(
                "Physical foam controls active; bias \(foam.bias, privacy: .public); power \(foam.power, privacy: .public); add per nominal 60 Hz step \(foam.amount, privacy: .public); decay \(foam.decay, privacy: .public) per second; source-free one-second retention \(foam.sourceFreeRetentionPerSecond, privacy: .public)"
            )
        }
    }
}

@MainActor
public struct OceanProbeSystem: System {
    static let surfaceName = "OceanProbeSurface"
    static let materialSourceName = "OceanMaterialSource"
    static let skyDomeName = "OceanSkyDome"

    private static let query = EntityQuery(
        where: .has(OceanProbeComponent.self)
    )
    private static let logger = Logger(
        subsystem: "dev.enchron.ocean-probe",
        category: "simulation"
    )

    private var state = OceanProbeSystemState()

    public init(scene: Scene) {
        Self.logger.info("OceanProbeSystem initialized in application runtime")
    }

    public mutating func update(context: SceneUpdateContext) {
        state.advance(
            deltaTime: context.deltaTime,
            entities: context.entities(
                matching: Self.query,
                updatingSystemWhen: .rendering
            )
        )
    }
}
