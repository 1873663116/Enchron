import Foundation
import PlaybackFFmpegBridge
import Synchronization

public struct PlaybackDebugEvent: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var sequenceNumber: UInt64
    public var timestamp: Date
    public var mediaSessionID: String?
    public var node: PlaybackNode?
    public var kind: String
    public var outcome: NodeOutcome?
    public var details: [String: String]
}

public struct MediaSessionDebugSummary: Codable, Equatable, Sendable {
    public var mediaSessionID: String
    public var bluRayPlaylistID: UInt32?
    public var sourceSummary: String
    public var sourceProvenance: String
    public var accessRequirement: String
    public var initialTimeSeconds: Double
    public var startsPaused: Bool
    public var initialRate: Float
    public var lifecycle: PlaybackLifecycle

    public init(_ session: MediaSessionRecord) {
        mediaSessionID = session.mediaSessionID
        bluRayPlaylistID = session.bluRayPlaylistID
        sourceSummary = session.source.privacySafeSummary
        sourceProvenance = session.source.provenance
        accessRequirement = session.source.accessRequirement
        initialTimeSeconds = session.initialTimeSeconds
        startsPaused = session.startsPaused
        initialRate = session.initialRate
        lifecycle = session.lifecycle
    }
}

public enum PlaybackActivationReapplyVerificationOutcome: String, Codable, Sendable {
    case monitoring, waitingForSufficientMedia, rateAlreadyActive, queued, reapplied
    case invalidatedByNewActivation, invalidatedBySeek, invalidatedByPause, invalidatedByRateChange
    case invalidatedByEpochChange, invalidatedByStop, invalidatedByClose, staleBeforeReapply, timedOut
}

public struct PlaybackActivationReapplyVerificationRecord: Codable, Equatable, Sendable {
    public var activationSequence: UInt64
    public var videoStreamEpoch: UInt64
    public var audioStreamEpoch: UInt64
    public var requestedRate: Float
    public var anchorValue: Int64
    public var anchorTimescale: Int32
    public var anchorFlags: UInt32
    public var anchorEpoch: Int64
    public var audioRequired: Bool
    public var videoHasSufficientMedia: Bool
    public var audioHasSufficientMedia: Bool
    public var directRate: Float64
    public var effectiveRate: Float64
    public var attemptCount: Int
    public var outcome: PlaybackActivationReapplyVerificationOutcome
}

public enum PlaybackTimelineProgressRecoveryOutcome: String, Codable, Sendable {
    case stalled, reanchorApplied, resumed, notResumed
}

public enum PlaybackTimelineProgressDetectionSource: String, Codable, Sendable {
    case blockedLanes, hostWatchdog
}

public struct PlaybackTimelineProgressRecoveryRecord: Codable, Equatable, Sendable {
    public var incidentID: UInt64
    public var outcome: PlaybackTimelineProgressRecoveryOutcome
    public var detectionSource: PlaybackTimelineProgressDetectionSource?
    public var detectingLanes: [String]
    public var watchdogCause: PlaybackTimelineHostWatchdogCause?
    public var watchdogConsecutiveObservationCount: Int?
    public var rateApplicationGeneration: UInt64
    public var videoStreamEpoch: UInt64
    public var audioStreamEpoch: UInt64
    public var requestedRate: Float
    public var frozenMediaTimeSeconds: Double
    public var previousUltimateSourceTimeSeconds: Double
    public var detectedUltimateSourceTimeSeconds: Double
    public var sourceTimeSeconds: Double
    public var directRate: Float64
    public var effectiveRate: Float64
    public var reanchorHostTimeSeconds: Double?
    public var postRecoveryMediaTimeSeconds: Double?
    public var postRecoveryUltimateSourceTimeSeconds: Double?
    public var attemptCount: Int
    public var videoSampleCount: UInt64
    public var acceptedRendererInputCount: UInt64
    public var audioSampleBufferCount: UInt64
    public var displayedFrameObservationCount: UInt64?
    public var flushCount: UInt64
}

public enum PlaybackTimelineControlReason: String, Codable, Equatable, Sendable {
    case activationReapply, audioTrackRollback, audioTrackRollbackFailure, audioTrackSelection
    case close, decoderBootstrap, decoderBootstrapPreActivation, deliveryLagRecovery
    case displayStallRecovery, firstSample, initialTimelineAnchor, inputTruncated
    case pause, play, playbackEnded, rateChange, rendererFailure
    case restoreEndedPresentation, seek, seekToEnd, timelineProgressRecovery
}

public struct PlaybackTimelineRateActivationRecord: Codable, Equatable, Sendable {
    public var reason: PlaybackTimelineControlReason
    public var mediaTimeSeconds: Double?
    public var hostTimeSeconds: Double?
    public var sequence: UInt64
    public var synchronousApplicationReturned: Bool
    public var currentVideoDeliveryGeneration: UInt64
    public var capturedVideoDeliveryGeneration: UInt64?
}

public struct PlaybackTimelineStopRecord: Codable, Equatable, Sendable {
    public var reason: PlaybackTimelineControlReason
    public var mediaTimeSeconds: Double?
    public var sequence: UInt64
    public var currentVideoDeliveryGeneration: UInt64
    public var capturedVideoDeliveryGeneration: UInt64?
}

public struct PlaybackTimelineControlStateRecord: Codable, Equatable, Sendable {
    public var isPrerolling: Bool
    public var hasStartedTimeline: Bool
    public var timelineStartRate: Float
    public var requestedTimelineStartSeconds: Double?
    public var lastRateActivation: PlaybackTimelineRateActivationRecord?
    public var lastStop: PlaybackTimelineStopRecord?

    public init(
        isPrerolling: Bool,
        hasStartedTimeline: Bool,
        timelineStartRate: Float,
        requestedTimelineStartSeconds: Double?,
        lastRateActivation: PlaybackTimelineRateActivationRecord? = nil,
        lastStop: PlaybackTimelineStopRecord? = nil
    ) {
        self.isPrerolling = isPrerolling
        self.hasStartedTimeline = hasStartedTimeline
        self.timelineStartRate = timelineStartRate
        self.requestedTimelineStartSeconds = requestedTimelineStartSeconds
        self.lastRateActivation = lastRateActivation
        self.lastStop = lastStop
    }
}

public struct PlaybackDebugSnapshotV1: Codable, Equatable, Sendable {
    public var schemaVersion = 1
    public var generatedAt = Date()
    public var lifecycle = PlaybackLifecycle.idle
    public var readinessState: String?
    public var mediaSession: MediaSessionDebugSummary?
    public var lastMediaSession: MediaSessionDebugSummary?
    public var lastOpenRejection: OpenRejectionRecord?
    public var lastControlRejection: ControlRejectionRecord?
    public var lastFailure: PlaybackFailureRecord?
    public var currentOperation: PlaybackOperationRecord?
    public var lastCompletedOperation: PlaybackOperationRecord?
    public var lastOpenOperation: PlaybackOperationRecord?
    public var providerOpen: ProviderOpenSnapshot?
    public var videoTrack: VideoTrackRecord?
    public var availableAudioTracks: [PlaybackAudioTrack] = []
    public var audioTrack: AudioTrackRecord?
    public var subtitleState: SubtitleStateRecord?
    public var lastMediaEvent: MediaEventRecord?
    public var lastVideoSample: VideoSampleRecord?
    public var lastAudioSample: AudioSampleRecord?
    public var lastRendererInput: RendererInputRecord?
    public var lastAcceptedRendererInput: RendererInputRecord?
    public var decoderBootstrap: DecoderBootstrapRecord?
    public var rendererState: RendererStateRecord?
    public var audioRendererState: AudioRendererStateRecord?
    public var activationReapplyVerification: PlaybackActivationReapplyVerificationRecord?
    public var timelineProgressRecovery: PlaybackTimelineProgressRecoveryRecord?
    public var deliveryContinuity: PlaybackDeliveryContinuityObservation?
    public var timelineControlState: PlaybackTimelineControlStateRecord?
    public var cleanupState: PlaybackCleanupStateRecord?
    public var realityKitBinding: RealityKitBindingRecord?
    public var presentationBinding: PresentationBindingRecord?
    public var presentationState: PresentationStateRecord?
    public var sourceReadObservation: PlaybackSourceReadObservation?
    public var platform: String?
    public var ffmpegBuildConfiguration: String?
    public var hardwareDisplayFacts = FactAvailability.notAvailable
    public var evidenceCorrelationIDs: [String] = []
    public var streamEpoch: UInt64 = 0
    public var formatRevision: UInt64 = 0
    public var sampleCount: UInt64 = 0
    public var audioSampleBufferCount: UInt64 = 0
    public var acceptedRendererInputCount: UInt64 = 0
    public var backpressureCount: UInt64 = 0
    public var staleRejectionCount: UInt64 = 0
    public var lastError: String?

    public init() {}
}

enum PlaybackCleanupStep {
    case videoProviderCancelled, audioProviderCancelled, audioRendererFlushed, videoRendererFlushed
}

public final class PlaybackDiagnosticsStore: @unchecked Sendable {
    private let lock = NSLock()
    private let listenerCount = Atomic<Int>(0)
    private let eventSequence = Atomic<UInt64>(0)
    private var currentSnapshot = PlaybackDebugSnapshotV1()
    private var timelineControlSequence: UInt64 = 0
    private var subscribers: [UUID: AsyncStream<PlaybackDebugEvent>.Continuation] = [:]
    private var observers: [UUID: @Sendable (PlaybackDebugEvent) -> Void] = [:]

    public var hasEventListeners: Bool {
        listenerCount.load(ordering: .relaxed) > 0
    }

    public init() {}

    deinit {
        let continuations = lock.withLock { () -> [AsyncStream<PlaybackDebugEvent>.Continuation] in
            let all = Array(subscribers.values)
            observers.removeAll()
            subscribers.removeAll()
            listenerCount.store(0, ordering: .relaxed)
            return all
        }
        continuations.forEach { $0.finish() }
    }

    public func snapshot() -> PlaybackDebugSnapshotV1 {
        lock.withLock {
            var result = currentSnapshot
            result.generatedAt = Date()
            return result
        }
    }

    public func events() -> AsyncStream<PlaybackDebugEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(256)) { continuation in
            lock.withLock {
                if subscribers.updateValue(continuation, forKey: id) == nil {
                    listenerCount.wrappingAdd(1, ordering: .releasing)
                }
            }
            continuation.onTermination = { [weak self] _ in self?.removeSubscriber(id) }
        }
    }

    @discardableResult
    public func emit(
        mediaSessionID: String? = nil,
        node: PlaybackNode? = nil,
        kind: String,
        outcome: NodeOutcome? = nil,
        details: @autoclosure () -> [String: String] = [:]
    ) -> PlaybackDebugEvent {
        let seq = eventSequence.wrappingAdd(1, ordering: .relaxed).newValue
        guard listenerCount.load(ordering: .acquiring) > 0 else {
            return PlaybackDebugEvent(
                schemaVersion: 1,
                sequenceNumber: seq,
                timestamp: Date(timeIntervalSinceReferenceDate: 0),
                mediaSessionID: mediaSessionID,
                node: node,
                kind: kind,
                outcome: outcome,
                details: [:]
            )
        }
        let resolvedDetails = details()
        let (event, continuations, eventObservers) = lock.withLock { () -> (PlaybackDebugEvent, [AsyncStream<PlaybackDebugEvent>.Continuation], [@Sendable (PlaybackDebugEvent) -> Void]) in
            let event = PlaybackDebugEvent(
                schemaVersion: 1,
                sequenceNumber: seq,
                timestamp: Date(),
                mediaSessionID: mediaSessionID,
                node: node,
                kind: kind,
                outcome: outcome,
                details: resolvedDetails
            )
            return (event, Array(subscribers.values), Array(observers.values))
        }
        continuations.forEach { $0.yield(event) }
        eventObservers.forEach { $0(event) }
        return event
    }

    func emitIfObserved(
        mediaSessionID: String? = nil,
        node: PlaybackNode? = nil,
        kind: @autoclosure () -> String,
        outcome: NodeOutcome? = nil,
        details: @autoclosure () -> [String: String] = [:]
    ) {
        guard listenerCount.load(ordering: .relaxed) > 0 else { return }
        _ = emit(
            mediaSessionID: mediaSessionID,
            node: node,
            kind: kind(),
            outcome: outcome,
            details: details()
        )
    }

    func addEventObserver(_ observer: @escaping @Sendable (PlaybackDebugEvent) -> Void) -> UUID {
        let id = UUID()
        lock.withLock {
            if observers.updateValue(observer, forKey: id) == nil {
                listenerCount.wrappingAdd(1, ordering: .releasing)
            }
        }
        return id
    }

    func removeEventObserver(_ id: UUID) {
        lock.withLock {
            if observers.removeValue(forKey: id) != nil {
                listenerCount.wrappingSubtract(1, ordering: .releasing)
            }
        }
    }

    public func recordSession(_ session: MediaSessionRecord?) {
        lock.withLock {
            if let session {
                currentSnapshot.mediaSession = MediaSessionDebugSummary(session)
                currentSnapshot.lifecycle = session.lifecycle
            } else {
                currentSnapshot.lastMediaSession = currentSnapshot.mediaSession
                currentSnapshot.mediaSession = nil
                currentSnapshot.lifecycle = .idle
            }
        }
    }

    public func recordProviderOpen(_ record: ProviderOpenSnapshot) { lock.withLock { currentSnapshot.providerOpen = record } }
    public func recordOpenRejection(_ record: OpenRejectionRecord) { lock.withLock { currentSnapshot.lastOpenRejection = record } }
    public func recordControlRejection(_ record: ControlRejectionRecord) { lock.withLock { currentSnapshot.lastControlRejection = record } }

    public func recordFailure(_ record: PlaybackFailureRecord, recordsLastError: Bool = true) {
        lock.withLock {
            currentSnapshot.lastFailure = record
            if recordsLastError { currentSnapshot.lastError = record.message }
        }
    }

    public func recordOperation(_ record: PlaybackOperationRecord) {
        lock.withLock {
            if record.state == .running {
                currentSnapshot.currentOperation = record
            } else {
                if currentSnapshot.currentOperation?.operationID == record.operationID { currentSnapshot.currentOperation = nil }
                currentSnapshot.lastCompletedOperation = record
                if record.kind == .open { currentSnapshot.lastOpenOperation = record }
            }
        }
    }

    public func recordVideoTrack(_ record: VideoTrackRecord) { lock.withLock { currentSnapshot.videoTrack = record } }
    public func recordAudioTrack(_ record: AudioTrackRecord?) { lock.withLock { currentSnapshot.audioTrack = record } }
    public func recordAvailableAudioTracks(_ tracks: [PlaybackAudioTrack]) { lock.withLock { currentSnapshot.availableAudioTracks = tracks } }
    public func recordSubtitleState(_ record: SubtitleStateRecord?) { lock.withLock { currentSnapshot.subtitleState = record } }

    public func recordMediaEvent(_ record: MediaEventRecord) {
        lock.withLock {
            currentSnapshot.lastMediaEvent = record
            currentSnapshot.streamEpoch = record.streamEpoch
            currentSnapshot.formatRevision = record.formatRevision
        }
    }

    public func recordVideoSample(_ record: VideoSampleRecord) {
        lock.withLock {
            currentSnapshot.lastVideoSample = record
            currentSnapshot.streamEpoch = record.streamEpoch
            currentSnapshot.formatRevision = record.formatRevision
            currentSnapshot.sampleCount += 1
        }
    }

    public func recordAudioSample(_ record: AudioSampleRecord) {
        lock.withLock {
            currentSnapshot.lastAudioSample = record
            currentSnapshot.audioSampleBufferCount += 1
        }
    }

    public func recordRendererInput(_ record: RendererInputRecord) {
        lock.withLock {
            currentSnapshot.lastRendererInput = record
            switch record.outcome {
            case .accepted:
                currentSnapshot.lastAcceptedRendererInput = record
                currentSnapshot.acceptedRendererInputCount += 1
            case .deferredByBackpressure: currentSnapshot.backpressureCount += 1
            case .rejectedAsStale: currentSnapshot.staleRejectionCount += 1
            case .failed: break
            }
        }
    }

    public func recordDecoderBootstrap(_ record: DecoderBootstrapRecord?) { lock.withLock { currentSnapshot.decoderBootstrap = record } }
    public func recordRendererState(_ record: RendererStateRecord) { lock.withLock { currentSnapshot.rendererState = record } }
    public func recordAudioRendererState(_ record: AudioRendererStateRecord?) { lock.withLock { currentSnapshot.audioRendererState = record } }
    public func recordActivationReapplyVerification(_ record: PlaybackActivationReapplyVerificationRecord) { lock.withLock { currentSnapshot.activationReapplyVerification = record } }
    public func recordTimelineProgressRecovery(_ record: PlaybackTimelineProgressRecoveryRecord) { lock.withLock { currentSnapshot.timelineProgressRecovery = record } }
    public func recordDeliveryContinuity(_ observation: PlaybackDeliveryContinuityObservation) { lock.withLock { currentSnapshot.deliveryContinuity = observation } }
    func recordTimelineControlState(_ refreshedState: PlaybackTimelineControlStateRecord) { lock.withLock { refreshTimelineControlStateLocked(refreshedState) } }

    @discardableResult
    func beginTimelineRateActivation(
        reason: PlaybackTimelineControlReason,
        mediaTimeSeconds: Double?,
        hostTimeSeconds: Double?,
        currentVideoDeliveryGeneration: UInt64,
        capturedVideoDeliveryGeneration: UInt64?,
        currentState: PlaybackTimelineControlStateRecord
    ) -> UInt64 {
        lock.withLock {
            timelineControlSequence &+= 1
            refreshTimelineControlStateLocked(currentState)
            currentSnapshot.timelineControlState?.lastRateActivation = PlaybackTimelineRateActivationRecord(
                reason: reason,
                mediaTimeSeconds: mediaTimeSeconds,
                hostTimeSeconds: hostTimeSeconds,
                sequence: timelineControlSequence,
                synchronousApplicationReturned: false,
                currentVideoDeliveryGeneration: currentVideoDeliveryGeneration,
                capturedVideoDeliveryGeneration: capturedVideoDeliveryGeneration
            )
            return timelineControlSequence
        }
    }

    func recordTimelineRateActivationReturned(sequence: UInt64) {
        lock.withLock {
            guard currentSnapshot.timelineControlState?.lastRateActivation?.sequence == sequence else { return }
            currentSnapshot.timelineControlState?.lastRateActivation?.synchronousApplicationReturned = true
        }
    }

    func recordTimelineStop(
        reason: PlaybackTimelineControlReason,
        mediaTimeSeconds: Double?,
        currentVideoDeliveryGeneration: UInt64,
        capturedVideoDeliveryGeneration: UInt64?,
        currentState: PlaybackTimelineControlStateRecord
    ) {
        lock.withLock {
            timelineControlSequence &+= 1
            refreshTimelineControlStateLocked(currentState)
            currentSnapshot.timelineControlState?.lastStop = PlaybackTimelineStopRecord(
                reason: reason,
                mediaTimeSeconds: mediaTimeSeconds,
                sequence: timelineControlSequence,
                currentVideoDeliveryGeneration: currentVideoDeliveryGeneration,
                capturedVideoDeliveryGeneration: capturedVideoDeliveryGeneration
            )
        }
    }

    func recordCleanupStep(_ step: PlaybackCleanupStep) {
        lock.withLock {
            var state = currentSnapshot.cleanupState ?? PlaybackCleanupStateRecord()
            switch step {
            case .videoProviderCancelled: state.videoProviderCancelled = true
            case .audioProviderCancelled: state.audioProviderCancelled = true
            case .audioRendererFlushed: state.audioRendererFlushed = true
            case .videoRendererFlushed: state.videoRendererFlushed = true
            }
            currentSnapshot.cleanupState = state
        }
    }

    public func recordRealityKitBinding(_ record: RealityKitBindingRecord?) { lock.withLock { currentSnapshot.realityKitBinding = record } }
    public func recordPresentationBinding(_ record: PresentationBindingRecord?) { lock.withLock { currentSnapshot.presentationBinding = record } }
    public func recordPresentationState(_ record: PresentationStateRecord?) { lock.withLock { currentSnapshot.presentationState = record } }

    public func recordPlatform(_ platform: String, hardwareDisplayFacts: FactAvailability) {
        lock.withLock {
            currentSnapshot.platform = platform
            currentSnapshot.ffmpegBuildConfiguration = String(cString: PBFFmpegBuildConfiguration())
            currentSnapshot.hardwareDisplayFacts = hardwareDisplayFacts
        }
    }

    public func recordError(_ message: String?) { lock.withLock { currentSnapshot.lastError = message } }
    public func recordStaleRejection() { lock.withLock { currentSnapshot.staleRejectionCount += 1 } }
    public func reset() { lock.withLock { currentSnapshot = PlaybackDebugSnapshotV1() } }
    private func removeSubscriber(_ id: UUID) {
        lock.withLock {
            if subscribers.removeValue(forKey: id) != nil {
                listenerCount.wrappingSubtract(1, ordering: .releasing)
            }
        }
    }

    private func refreshTimelineControlStateLocked(_ refreshedState: PlaybackTimelineControlStateRecord) {
        var refreshed = refreshedState
        refreshed.lastRateActivation = currentSnapshot.timelineControlState?.lastRateActivation
        refreshed.lastStop = currentSnapshot.timelineControlState?.lastStop
        currentSnapshot.timelineControlState = refreshed
    }
}
