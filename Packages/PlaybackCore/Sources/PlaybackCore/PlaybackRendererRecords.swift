import Foundation

public enum MediaEventKind: String, Codable, Sendable {
    case sample, formatChanged, flush, end, error
}

public struct MediaEventRecord: Codable, Equatable, Sendable {
    public var eventID: String
    public var mediaSessionID: String
    public var videoTrackID: String
    public var streamEpoch: UInt64
    public var formatRevision: UInt64
    public var kind: MediaEventKind
    public var providerProvenance: String = "unknown"
}

public struct VideoSampleRecord: Codable, Equatable, Sendable {
    public var mediaSessionID: String
    public var videoTrackID: String
    public var sourceEventID: String
    public var streamEpoch: UInt64
    public var formatRevision: UInt64
    public var inputKind: RendererInputKind
    public var presentationTimeSeconds: Double
    public var decodeTimeSeconds: Double?
    public var durationSeconds: Double
    public var mediaSubtype: String
    public var dimensions: String
    public var sampleCount: Int = 1
    public var formatIdentity: String = "unknown"
    public var syncSummary: String = "unknown"
    public var dependencySummary: String = "unknown"
    public var formatSignaling: VideoFormatSignalingSummary = .init(provenance: "sample")
    public var payloadOwnershipState: String = "unknown"
}

public enum RendererInputOutcome: String, Codable, Sendable {
    case accepted, deferredByBackpressure, rejectedAsStale, failed
}

public struct DecoderBootstrapRecord: Codable, Equatable, Sendable {
    public var mediaSessionID: String
    public var streamEpoch: UInt64
    public var targetDecodeTimeSeconds: Double
    public var lastDecodeTimeSeconds: Double?
    public var immediateEnqueueCount: UInt64 = 0
    public var targetRate: Float
    public var complete: Bool
}

public struct RendererInputRecord: Codable, Equatable, Sendable {
    public var mediaSessionID: String
    public var sourceEventID: String
    public var videoTrackID: String = "unknown"
    public var streamEpoch: UInt64
    public var formatRevision: UInt64 = 1
    public var graphRevision: UInt64
    public var inputKind: RendererInputKind = .compressed
    public var timelineConfiguredBeforeFirstEnqueue: Bool = false
    public var action: String
    public var outcome: RendererInputOutcome
    public var formatSignaling: VideoFormatSignalingSummary?
}

public struct RealityKitBindingRecord: Codable, Equatable, Sendable {
    public var mediaSessionID: String
    public var bindingID: String
    public var graphID: String = "unknown"
    public var rendererIdentity: String
    public var componentAttached: Bool = true
    public var componentRendererIdentity: String = "unknown"
    public var entityIdentity: String
    public var active: Bool
}

public struct PresentationBindingRecord: Codable, Equatable, Sendable {
    public var mediaSessionID: String
    public var presentationBindingID: String
    public var rendererBindingID: String = "unknown"
    public var realityViewIdentity: String
    public var entityAttached: Bool
    public var platform: String
    public var provenance: String
    public var appAdapterKind: String = "unknown"
    public var sceneContainer: ObservedStringFact = .init(.notExposed)
    public var sceneLifecycle: ObservedStringFact = .init(.notExposed)
}

public struct PresentationStateRecord: Codable, Equatable, Sendable {
    public var mediaSessionID: String
    public var requestedMode: String
    public var phase: String
    public var platform: String
    public var sceneContainer: ObservedStringFact
    public var realityViewIdentity: ObservedStringFact
    public var entityParentIdentity: ObservedStringFact
    public var desiredImmersiveViewingMode: ObservedStringFact
    public var actualImmersiveViewingMode: ObservedStringFact
    public var desiredViewingMode: ObservedStringFact
    public var actualViewingMode: ObservedStringFact
    public var desiredSpatialVideoMode: ObservedStringFact
    public var actualSpatialVideoMode: ObservedStringFact
    public var componentRenderingStatus: ObservedStringFact?
    public var displayedPixelBuffer: Bool?
    public var audioSessionActive: Bool?
    public var transitionResult: ObservedStringFact
    public var transitionError: ObservedStringFact

    public init(
        mediaSessionID: String,
        requestedMode: String,
        phase: String,
        platform: String,
        sceneContainer: ObservedStringFact = .init(.notExposed),
        realityViewIdentity: ObservedStringFact = .init(.notExposed),
        entityParentIdentity: ObservedStringFact = .init(.notExposed),
        desiredImmersiveViewingMode: ObservedStringFact = .init(.notExposed),
        actualImmersiveViewingMode: ObservedStringFact = .init(.notExposed),
        desiredViewingMode: ObservedStringFact = .init(.notExposed),
        actualViewingMode: ObservedStringFact = .init(.notExposed),
        desiredSpatialVideoMode: ObservedStringFact = .init(.notExposed),
        actualSpatialVideoMode: ObservedStringFact = .init(.notExposed),
        componentRenderingStatus: ObservedStringFact? = nil,
        displayedPixelBuffer: Bool? = nil,
        audioSessionActive: Bool? = nil,
        transitionResult: ObservedStringFact = .init(.notExposed),
        transitionError: ObservedStringFact = .init(.none)
    ) {
        self.mediaSessionID = mediaSessionID
        self.requestedMode = requestedMode
        self.phase = phase
        self.platform = platform
        self.sceneContainer = sceneContainer
        self.realityViewIdentity = realityViewIdentity
        self.entityParentIdentity = entityParentIdentity
        self.desiredImmersiveViewingMode = desiredImmersiveViewingMode
        self.actualImmersiveViewingMode = actualImmersiveViewingMode
        self.desiredViewingMode = desiredViewingMode
        self.actualViewingMode = actualViewingMode
        self.desiredSpatialVideoMode = desiredSpatialVideoMode
        self.actualSpatialVideoMode = actualSpatialVideoMode
        self.componentRenderingStatus = componentRenderingStatus
        self.displayedPixelBuffer = displayedPixelBuffer
        self.audioSessionActive = audioSessionActive
        self.transitionResult = transitionResult
        self.transitionError = transitionError
    }
}
