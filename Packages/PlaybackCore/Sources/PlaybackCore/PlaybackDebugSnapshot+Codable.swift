import Foundation

private enum PlaybackDebugSnapshotV1CodingKey: String, CodingKey {
    case schemaVersion, generatedAt, lifecycle, mediaSession, lastMediaSession
    case lastOpenRejection, lastControlRejection, lastFailure, currentOperation
    case lastCompletedOperation, lastOpenOperation, providerOpen, videoTrack
    case availableAudioTracks, audioTrack, subtitleState, lastMediaEvent
    case lastVideoSample, lastAudioSample, lastRendererInput, lastAcceptedRendererInput
    case decoderBootstrap, rendererState, audioRendererState, timelineProgressRecovery
    case deliveryContinuity, timelineControlState, realityKitBinding, presentationBinding
    case presentationState, platform, ffmpegBuildConfiguration, hardwareDisplayFacts
    case evidenceCorrelationIDs, streamEpoch, formatRevision, sampleCount
    case audioSampleBufferCount, acceptedRendererInputCount, backpressureCount
    case staleRejectionCount, lastError
}

extension PlaybackDebugSnapshotV1 {
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: PlaybackDebugSnapshotV1CodingKey.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        generatedAt = try c.decode(Date.self, forKey: .generatedAt)
        lifecycle = try c.decode(PlaybackLifecycle.self, forKey: .lifecycle)
        mediaSession = try c.decodeIfPresent(MediaSessionDebugSummary.self, forKey: .mediaSession)
        lastMediaSession = try c.decodeIfPresent(MediaSessionDebugSummary.self, forKey: .lastMediaSession)
        lastOpenRejection = try c.decodeIfPresent(OpenRejectionRecord.self, forKey: .lastOpenRejection)
        lastControlRejection = try c.decodeIfPresent(ControlRejectionRecord.self, forKey: .lastControlRejection)
        lastFailure = try c.decodeIfPresent(PlaybackFailureRecord.self, forKey: .lastFailure)
        currentOperation = try c.decodeIfPresent(PlaybackOperationRecord.self, forKey: .currentOperation)
        lastCompletedOperation = try c.decodeIfPresent(PlaybackOperationRecord.self, forKey: .lastCompletedOperation)
        lastOpenOperation = try c.decodeIfPresent(PlaybackOperationRecord.self, forKey: .lastOpenOperation)
        providerOpen = try c.decodeIfPresent(ProviderOpenSnapshot.self, forKey: .providerOpen)
        videoTrack = try c.decodeIfPresent(VideoTrackRecord.self, forKey: .videoTrack)
        availableAudioTracks = try c.decodeIfPresent([PlaybackAudioTrack].self, forKey: .availableAudioTracks) ?? []
        audioTrack = try c.decodeIfPresent(AudioTrackRecord.self, forKey: .audioTrack)
        subtitleState = try c.decodeIfPresent(SubtitleStateRecord.self, forKey: .subtitleState)
        lastMediaEvent = try c.decodeIfPresent(MediaEventRecord.self, forKey: .lastMediaEvent)
        lastVideoSample = try c.decodeIfPresent(VideoSampleRecord.self, forKey: .lastVideoSample)
        lastAudioSample = try c.decodeIfPresent(AudioSampleRecord.self, forKey: .lastAudioSample)
        lastRendererInput = try c.decodeIfPresent(RendererInputRecord.self, forKey: .lastRendererInput)
        lastAcceptedRendererInput = try c.decodeIfPresent(RendererInputRecord.self, forKey: .lastAcceptedRendererInput)
        decoderBootstrap = try c.decodeIfPresent(DecoderBootstrapRecord.self, forKey: .decoderBootstrap)
        rendererState = try c.decodeIfPresent(RendererStateRecord.self, forKey: .rendererState)
        audioRendererState = try c.decodeIfPresent(AudioRendererStateRecord.self, forKey: .audioRendererState)
        timelineProgressRecovery = try c.decodeIfPresent(PlaybackTimelineProgressRecoveryRecord.self, forKey: .timelineProgressRecovery)
        deliveryContinuity = try c.decodeIfPresent(PlaybackDeliveryContinuityObservation.self, forKey: .deliveryContinuity)
        timelineControlState = try c.decodeIfPresent(PlaybackTimelineControlStateRecord.self, forKey: .timelineControlState)
        realityKitBinding = try c.decodeIfPresent(RealityKitBindingRecord.self, forKey: .realityKitBinding)
        presentationBinding = try c.decodeIfPresent(PresentationBindingRecord.self, forKey: .presentationBinding)
        presentationState = try c.decodeIfPresent(PresentationStateRecord.self, forKey: .presentationState)
        platform = try c.decodeIfPresent(String.self, forKey: .platform)
        ffmpegBuildConfiguration = try c.decodeIfPresent(String.self, forKey: .ffmpegBuildConfiguration)
        hardwareDisplayFacts = try c.decode(FactAvailability.self, forKey: .hardwareDisplayFacts)
        evidenceCorrelationIDs = try c.decode([String].self, forKey: .evidenceCorrelationIDs)
        streamEpoch = try c.decode(UInt64.self, forKey: .streamEpoch)
        formatRevision = try c.decode(UInt64.self, forKey: .formatRevision)
        sampleCount = try c.decode(UInt64.self, forKey: .sampleCount)
        audioSampleBufferCount = try c.decode(UInt64.self, forKey: .audioSampleBufferCount)
        acceptedRendererInputCount = try c.decode(UInt64.self, forKey: .acceptedRendererInputCount)
        backpressureCount = try c.decode(UInt64.self, forKey: .backpressureCount)
        staleRejectionCount = try c.decode(UInt64.self, forKey: .staleRejectionCount)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
    }
}
