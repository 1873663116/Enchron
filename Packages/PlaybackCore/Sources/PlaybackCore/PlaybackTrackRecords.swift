import Foundation

public struct VideoTrackRecord: Codable, Equatable, Sendable {
    public var mediaSessionID: String
    public var videoTrackID: String
    public var rawSourceMapping: String
    public var codecName: String
    public var sourceSnapshotID: String = "unknown"
    public var dimensions: String = "unknown"
    public var nominalFrameRate: Double = 0
    public var timebase: ObservedStringFact = .init(.notExposed)
    public var formatSummary: String = "unknown"
    public var selected: Bool
    public var notSelectedReason: String?
}

public struct AudioTrackRecord: Codable, Equatable, Sendable {
    public var mediaSessionID: String
    public var audioTrackID: String
    public var rawStreamIndex: Int
    public var codecName: String
    public var sampleRate: Int
    public var channelCount: Int
    public var selected: Bool
}

public enum SubtitleTrackOutcome: String, Codable, Equatable, Sendable {
    case notSelected, selected, producing, producedNothing, unsupported, retired
}

public struct SubtitleStateRecord: Codable, Equatable, Sendable {
    public var availableTracks: [PlaybackSubtitleTrack]
    public var selectedTrackID: PlaybackSubtitleTrack.ID?
    public var activeCueIDs: [PlaybackSubtitleCue.ID]
    public var streamEpoch: UInt64
    public var selectionGeneration: UInt64
    public var suppressesActiveCues: Bool
    public var outcome: SubtitleTrackOutcome = .notSelected
}

public struct AudioDeliveryObservation: Codable, Equatable, Sendable {
    public var providerKind: String
    public var sourceCodecName: String
    public var mediaSubtype: String
    public var formatID: String
    public var formatFlags: UInt32
    public var sourceSampleRate: Int
    public var deliveredSampleRate: Double
    public var sourceChannelCount: Int
    public var deliveredChannelCount: UInt32
    public var bitsPerChannel: UInt32
    public var bytesPerFrame: UInt32
    public var framesPerPacket: UInt32
    public var isFloatPCM: Bool
    public var isInterleaved: Bool?
    public var channelLayoutTag: UInt32?
    public var presentationTimestampsMonotonic: Bool
    public var timestampObservationCount: UInt64
    public var trueHDDecoderInputPacketCount: UInt64?
    public var trueHDDecoderBatchCount: UInt64?
    public var trueHDAggregatedDecoderBatchCount: UInt64?
    public var trueHDOutputSampleBufferCount: UInt64?
    public var trueHDLastDecoderBatchInputPacketCount: UInt32?

    public init(
        providerKind: String,
        sourceCodecName: String,
        mediaSubtype: String,
        formatID: String,
        formatFlags: UInt32,
        sourceSampleRate: Int,
        deliveredSampleRate: Double,
        sourceChannelCount: Int,
        deliveredChannelCount: UInt32,
        bitsPerChannel: UInt32,
        bytesPerFrame: UInt32,
        framesPerPacket: UInt32,
        isFloatPCM: Bool,
        isInterleaved: Bool?,
        channelLayoutTag: UInt32?,
        presentationTimestampsMonotonic: Bool,
        timestampObservationCount: UInt64,
        trueHDDecoderInputPacketCount: UInt64? = nil,
        trueHDDecoderBatchCount: UInt64? = nil,
        trueHDAggregatedDecoderBatchCount: UInt64? = nil,
        trueHDOutputSampleBufferCount: UInt64? = nil,
        trueHDLastDecoderBatchInputPacketCount: UInt32? = nil
    ) {
        self.providerKind = providerKind
        self.sourceCodecName = sourceCodecName
        self.mediaSubtype = mediaSubtype
        self.formatID = formatID
        self.formatFlags = formatFlags
        self.sourceSampleRate = sourceSampleRate
        self.deliveredSampleRate = deliveredSampleRate
        self.sourceChannelCount = sourceChannelCount
        self.deliveredChannelCount = deliveredChannelCount
        self.bitsPerChannel = bitsPerChannel
        self.bytesPerFrame = bytesPerFrame
        self.framesPerPacket = framesPerPacket
        self.isFloatPCM = isFloatPCM
        self.isInterleaved = isInterleaved
        self.channelLayoutTag = channelLayoutTag
        self.presentationTimestampsMonotonic = presentationTimestampsMonotonic
        self.timestampObservationCount = timestampObservationCount
        self.trueHDDecoderInputPacketCount = trueHDDecoderInputPacketCount
        self.trueHDDecoderBatchCount = trueHDDecoderBatchCount
        self.trueHDAggregatedDecoderBatchCount = trueHDAggregatedDecoderBatchCount
        self.trueHDOutputSampleBufferCount = trueHDOutputSampleBufferCount
        self.trueHDLastDecoderBatchInputPacketCount = trueHDLastDecoderBatchInputPacketCount
    }
}

public struct AudioSampleRecord: Codable, Equatable, Sendable {
    public var mediaSessionID: String
    public var audioTrackID: String
    public var streamEpoch: UInt64
    public var rawStreamIndex: Int
    public var presentationTimeSeconds: Double
    public var durationSeconds: Double
    public var sampleRate: Int
    public var channelCount: Int
    public var sampleCount: Int
    public var payloadOwnershipState: String
    public var deliveryObservation: AudioDeliveryObservation?

    public init(
        mediaSessionID: String,
        audioTrackID: String,
        streamEpoch: UInt64,
        rawStreamIndex: Int = -1,
        presentationTimeSeconds: Double,
        durationSeconds: Double,
        sampleRate: Int = 0,
        channelCount: Int = 0,
        sampleCount: Int,
        payloadOwnershipState: String = "unknown",
        deliveryObservation: AudioDeliveryObservation? = nil
    ) {
        self.mediaSessionID = mediaSessionID
        self.audioTrackID = audioTrackID
        self.streamEpoch = streamEpoch
        self.rawStreamIndex = rawStreamIndex
        self.presentationTimeSeconds = presentationTimeSeconds
        self.durationSeconds = durationSeconds
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.sampleCount = sampleCount
        self.payloadOwnershipState = payloadOwnershipState
        self.deliveryObservation = deliveryObservation
    }

    private enum CodingKeys: String, CodingKey {
        case mediaSessionID, audioTrackID, streamEpoch, rawStreamIndex
        case presentationTimeSeconds, durationSeconds, sampleRate, channelCount
        case sampleCount, payloadOwnershipState, deliveryObservation
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mediaSessionID = try c.decode(String.self, forKey: .mediaSessionID)
        audioTrackID = try c.decode(String.self, forKey: .audioTrackID)
        streamEpoch = try c.decode(UInt64.self, forKey: .streamEpoch)
        rawStreamIndex = try c.decodeIfPresent(Int.self, forKey: .rawStreamIndex) ?? -1
        presentationTimeSeconds = try c.decode(Double.self, forKey: .presentationTimeSeconds)
        durationSeconds = try c.decode(Double.self, forKey: .durationSeconds)
        sampleRate = try c.decodeIfPresent(Int.self, forKey: .sampleRate) ?? 0
        channelCount = try c.decodeIfPresent(Int.self, forKey: .channelCount) ?? 0
        sampleCount = try c.decode(Int.self, forKey: .sampleCount)
        payloadOwnershipState = try c.decodeIfPresent(String.self, forKey: .payloadOwnershipState) ?? "unknown"
        deliveryObservation = try c.decodeIfPresent(AudioDeliveryObservation.self, forKey: .deliveryObservation)
    }
}

public struct AudioRendererStateRecord: Codable, Equatable, Sendable {
    public var mediaSessionID: String
    public var graphID: String
    public var rendererIdentity: String
    public var videoRendererIdentity: String
    public var synchronizerIdentity: String
    public var streamEpoch: UInt64
    public var enqueuedSampleBufferCount: UInt64
    public var enqueuedAudioFrameCount: UInt64
    public var status: String
    public var isReadyForMoreMediaData: Bool
    public var hasSufficientMediaDataForReliablePlaybackStart: Bool
    public var volume: Float
    public var muted: Bool
    public var error: String?

    public init(
        mediaSessionID: String,
        graphID: String = "unknown",
        rendererIdentity: String,
        videoRendererIdentity: String = "unknown",
        synchronizerIdentity: String = "unknown",
        streamEpoch: UInt64,
        enqueuedSampleBufferCount: UInt64,
        enqueuedAudioFrameCount: UInt64,
        status: String = "unknown",
        isReadyForMoreMediaData: Bool = false,
        hasSufficientMediaDataForReliablePlaybackStart: Bool = false,
        volume: Float,
        muted: Bool,
        error: String?
    ) {
        self.mediaSessionID = mediaSessionID
        self.graphID = graphID
        self.rendererIdentity = rendererIdentity
        self.videoRendererIdentity = videoRendererIdentity
        self.synchronizerIdentity = synchronizerIdentity
        self.streamEpoch = streamEpoch
        self.enqueuedSampleBufferCount = enqueuedSampleBufferCount
        self.enqueuedAudioFrameCount = enqueuedAudioFrameCount
        self.status = status
        self.isReadyForMoreMediaData = isReadyForMoreMediaData
        self.hasSufficientMediaDataForReliablePlaybackStart = hasSufficientMediaDataForReliablePlaybackStart
        self.volume = volume
        self.muted = muted
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case mediaSessionID, graphID, rendererIdentity, videoRendererIdentity
        case synchronizerIdentity, streamEpoch, enqueuedSampleBufferCount, enqueuedAudioFrameCount
        case status, isReadyForMoreMediaData, hasSufficientMediaDataForReliablePlaybackStart
        case volume, muted, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mediaSessionID = try c.decode(String.self, forKey: .mediaSessionID)
        graphID = try c.decodeIfPresent(String.self, forKey: .graphID) ?? "unknown"
        rendererIdentity = try c.decode(String.self, forKey: .rendererIdentity)
        videoRendererIdentity = try c.decodeIfPresent(String.self, forKey: .videoRendererIdentity) ?? "unknown"
        synchronizerIdentity = try c.decodeIfPresent(String.self, forKey: .synchronizerIdentity) ?? "unknown"
        streamEpoch = try c.decode(UInt64.self, forKey: .streamEpoch)
        enqueuedSampleBufferCount = try c.decode(UInt64.self, forKey: .enqueuedSampleBufferCount)
        enqueuedAudioFrameCount = try c.decode(UInt64.self, forKey: .enqueuedAudioFrameCount)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "unknown"
        isReadyForMoreMediaData = try c.decodeIfPresent(Bool.self, forKey: .isReadyForMoreMediaData) ?? false
        hasSufficientMediaDataForReliablePlaybackStart = try c.decodeIfPresent(Bool.self, forKey: .hasSufficientMediaDataForReliablePlaybackStart) ?? false
        volume = try c.decode(Float.self, forKey: .volume)
        muted = try c.decode(Bool.self, forKey: .muted)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}
