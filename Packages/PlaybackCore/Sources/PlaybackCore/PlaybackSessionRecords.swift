import Foundation
import SampleBufferRendering

public enum PlaybackOperationKind: String, Codable, Sendable {
    case open, play, pause, setRate, setStereoLayout, setProjection, setFormatOverrides, seek, close
}

public enum PlaybackOperationState: String, Codable, Sendable {
    case running, completed, failed, terminatedByCleanup
}

struct PlaybackArtifactEventName: RawRepresentable, Equatable, Sendable {
    let rawValue: String

    static func operationStarted(_ kind: PlaybackOperationKind) -> Self {
        Self(rawValue: "operation.\(kind.rawValue).started")
    }

    static func operationFinished(_ kind: PlaybackOperationKind, as state: PlaybackOperationState) -> Self {
        if state == .running { preconditionFailure("A running playback operation cannot be finished.") }
        return Self(rawValue: "operation.\(kind.rawValue).\(state.rawValue)")
    }

    static func controlRejected(_ kind: PlaybackOperationKind) -> Self {
        Self(rawValue: "control.\(kind.rawValue).rejected")
    }

    static func providerControl(_ kind: MediaEventKind) -> Self {
        switch kind {
        case .formatChanged: Self(rawValue: "provider.formatChanged")
        case .flush: Self(rawValue: "provider.flush")
        case .sample, .end, .error: preconditionFailure("Only provider formatChanged and flush events are control events.")
        }
    }

    static func renderer(_ kind: RendererFailureKind, warning: Bool) -> Self {
        Self(rawValue: "\(kind == .video ? "videoRenderer" : "audioRenderer").\(warning ? "warning" : "failed")")
    }
}

public struct PlaybackOperationRecord: Codable, Equatable, Sendable {
    public var operationID: String = UUID().uuidString
    public var mediaSessionID: String
    public var kind: PlaybackOperationKind
    public var state: PlaybackOperationState = .running
    public var startedAt: Date = Date()
    public var completedAt: Date?
    public var targetTimeSeconds: Double?
    public var targetRate: Float?
    public var failure: String?

    public func finishing(as state: PlaybackOperationState, failure: String? = nil, at date: Date = Date()) -> Self {
        var result = self
        result.state = state
        result.completedAt = date
        result.failure = failure
        return result
    }
}

public struct RendererStateRecord: Codable, Equatable, Sendable {
    public var mediaSessionID: String
    public var graphID: String = "unknown"
    public var graphRevision: UInt64
    public var streamEpoch: UInt64 = 1
    public var rendererIdentity: String = "unknown"
    public var synchronizerIdentity: String = "unknown"
    public var timelineConfigured: Bool = false
    public var currentTimeSeconds: Double
    public var rate: Float
    public var actualTimebaseRate: Float?
    public var effectiveTimebaseRate: Float?
    public var timebaseSourceType: String?
    public var timebaseSourceTimeSeconds: Double?
    public var timebaseUltimateSourceTimeSeconds: Double?
    public var rendererStatus: String
    public var rendererError: String?
    public var inputModel: String?
    public var displayedPixelBuffer: Bool
    public var displayedFrameObservationCount: UInt64?
    public var flushCount: UInt64
}

public struct PlaybackCleanupStateRecord: Codable, Equatable, Sendable {
    public var videoProviderCancelled = false
    public var audioProviderCancelled = false
    public var audioRendererFlushed = false
    public var videoRendererFlushed = false

    public init() {}
}

public struct MediaSourceRecord: Codable, Equatable, Sendable {
    public var locator: URL
    public var provenance: String
    public var privacySafeSummary: String
    public var accessRequirement: String
}

public struct MediaSessionRecord: Codable, Equatable, Sendable {
    public let mediaSessionID: String
    public let source: MediaSourceRecord
    public let bluRayPlaylistID: UInt32?
    public let initialTimeSeconds: Double
    public let startsPaused: Bool
    public let initialRate: Float
    public var lifecycle: PlaybackLifecycle

    public init(
        mediaSessionID: String,
        source: MediaSourceRecord,
        initialTimeSeconds: Double,
        startsPaused: Bool,
        initialRate: Float? = nil,
        lifecycle: PlaybackLifecycle = .opening,
        bluRayPlaylistID: UInt32? = nil
    ) {
        self.mediaSessionID = mediaSessionID
        self.source = source
        self.bluRayPlaylistID = bluRayPlaylistID
        self.initialTimeSeconds = initialTimeSeconds
        self.startsPaused = startsPaused
        self.initialRate = initialRate ?? (startsPaused ? 0 : 1)
        self.lifecycle = lifecycle
    }
}

public struct OpenRejectionRecord: Codable, Equatable, Sendable {
    public var sourceSummary: String
    public var reason: String
    public var occupyingMediaSessionID: String?
}

public struct ControlRejectionRecord: Codable, Equatable, Sendable {
    public var mediaSessionID: String
    public var kind: PlaybackOperationKind
    public var reason: String
    public var targetTimeSeconds: Double?
    public var targetRate: Float?
}

public struct PlaybackFailureRecord: Codable, Equatable, Sendable {
    public var failureID: String = UUID().uuidString
    public var mediaSessionID: String
    public var node: PlaybackNode
    public var stage: String
    public var errorType: String
    public var message: String
    public var recoverability: String
    public var rendererKind: String?
    public var requiresFlushToResumeDecoding: Bool?
    public var progressAgeMilliseconds: Double?
}

public enum OpenAdmission: Equatable, Sendable {
    case accepted(MediaSessionRecord)
    case rejected(OpenRejectionRecord)
}

public struct ProviderOpenSnapshot: Codable, Equatable, Sendable {
    public var schemaVersion: Int = 1
    public var snapshotID: String = UUID().uuidString
    public var mediaSessionID: String
    public var sourceSummary: String = "unknown"
    public var providerKind: String
    public var openStatus: String = "opened"
    public var containerFormat: String = "unknown"
    public var durationSeconds: Double = 0
    public var seekability: ObservedStringFact = .init(.unknown)
    public var observedVideoTrackCount: Int = 1
    public var selectedRawTrackMapping: ObservedStringFact = .init(.notExposed)
    public var codecName: String = "unknown"
    public var codecTag: String = "unknown"
    public var codecProfile: ObservedStringFact = .init(.notExposed)
    public var codecLevel: ObservedStringFact = .init(.notExposed)
    public var isMVHEVC: Bool?
    public var dimensions: String = "unknown"
    public var nominalFrameRate: Double = 0
    public var timebase: ObservedStringFact = .init(.notExposed)
    public var codecConfigurationSummary: ObservedStringFact = .init(.notExposed)
    public var formatSignaling: VideoFormatSignalingSummary = .init(provenance: "providerOpen")
}
