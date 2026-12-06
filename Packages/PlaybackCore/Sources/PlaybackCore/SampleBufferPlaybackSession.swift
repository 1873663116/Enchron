@preconcurrency import AVFoundation
import AudioToolbox
import Foundation
import OSLog
import SampleBufferRendering

protocol RendererFailureMonitoring: AnyObject {
    func start(handler: @escaping @Sendable (RendererFailureFact) -> Void)
    func stop()
}

struct PlaybackPrerollRequirement: Equatable {
    let timelineStart: CMTime
    let videoEnd: CMTime
    let audioEnd: CMTime
}

enum PlaybackBufferingPolicy {
    static let seekAudioLeadSeconds = 0.2

    static let deliveryLagRecoveryTriggerSeconds = 0.5

    static let deliveryLagRecoveryLeadSeconds = 1.0

    static let endOfMediaToleranceSeconds = 1.0

    #if os(visionOS)
        static let opportunisticAudioMaximumLeadSeconds = 6.0
    #else
        static let opportunisticAudioMaximumLeadSeconds = 1.0
    #endif

    static let audioPrerollTimeout: Duration = .seconds(5)
    static let audioPrerollPollInterval: Duration = .milliseconds(5)

    static let seekProgressStallTimeout: Duration = .seconds(5)
    static let transportBoundStallLimit: Duration = .seconds(120)
    static var effectiveStallLimit: Duration {
#if DEBUG
        if let override = PlaybackDebugTuning.stallLimitOverride { return override }
#endif
        return transportBoundStallLimit
    }

    static let pendingReadPollInterval: Duration = .seconds(1)

    static let rendererFlushProbeBudget: Duration = .milliseconds(250)

    static func seekRequirement(
        target: CMTime,
        durationSeconds: Double
    ) -> PlaybackPrerollRequirement {
        PlaybackPrerollRequirement(
            timelineStart: target,
            videoEnd: target,
            audioEnd: clampedEnd(
                from: target,
                leadSeconds: seekAudioLeadSeconds,
                durationSeconds: durationSeconds
            )
        )
    }

    static func deliveryLagRecoveryRequirement(
        timelineTime: CMTime,
        durationSeconds: Double,
        leadFrames: Int,
        nominalFrameRate: Double
    ) -> PlaybackPrerollRequirement {
        var videoLeadSeconds = deliveryLagRecoveryLeadSeconds
        if nominalFrameRate > 0, leadFrames > 1 {
            videoLeadSeconds = min(
                videoLeadSeconds,
                Double(leadFrames - 1) / nominalFrameRate
            )
        }
        return PlaybackPrerollRequirement(
            timelineStart: timelineTime,
            videoEnd: clampedEnd(
                from: timelineTime,
                leadSeconds: videoLeadSeconds,
                durationSeconds: durationSeconds
            ),
            audioEnd: clampedEnd(
                from: timelineTime,
                leadSeconds: deliveryLagRecoveryLeadSeconds,
                durationSeconds: durationSeconds
            )
        )
    }

    private static func clampedEnd(
        from start: CMTime,
        leadSeconds: Double,
        durationSeconds: Double
    ) -> CMTime {
        let unboundedEnd = start.seconds + leadSeconds
        let endSeconds = if durationSeconds.isFinite, durationSeconds > 0 {
            min(unboundedEnd, durationSeconds)
        } else {
            unboundedEnd
        }
        return CMTime(seconds: endSeconds, preferredTimescale: 60_000)
    }
}

public final class SampleBufferPlaybackSession: @unchecked Sendable {
    struct EndState {
        var requiresAudio = false
        var videoProviderEnded = false
        var audioProviderEnded = true
        var maximumVideoPresentationTime: CMTime?
        var maximumVideoPresentationTimeBeforeDuration: CMTime?
        var videoPresentationEnd: CMTime?
        var audioPresentationEnd: CMTime?
        var didReportEnd = false
        var isClosed = false
    }

    struct SubtitleState {
        var availableTracks: [PlaybackSubtitleTrack] = []
        var sourceURLByTrackID: [PlaybackSubtitleTrack.ID: URL] = [:]
        var externalSourceIDByTrackID: [PlaybackSubtitleTrack.ID: String] = [:]
        var preparedExternalTracks: [PlaybackSubtitleTrack.ID: PreparedSubtitleTrack] = [:]
        var externalPreparations: [UUID: ExternalSubtitlePreparation] = [:]
        var externalPreparationIDBySource: [String: UUID] = [:]
        var selectedTrackID: PlaybackSubtitleTrack.ID?
        var pendingSelectionTrackID: PlaybackSubtitleTrack.ID?
        var cues: [PlaybackSubtitleCue] = []
        var frameRenderer: SubtitleFrameRendering?
        var activeFrame: PlaybackSubtitleFrame?
        var outcome: SubtitleTrackOutcome = .notSelected
        var streamEpoch: UInt64 = 1
        var selectionGeneration: UInt64 = 0
        var suppressesActiveCues = false
        var isClosed = false
        var lastPublishedCueIDs: [PlaybackSubtitleCue.ID] = []
    }

    struct ExternalSubtitlePreparation {
        let id: UUID
        let task: Task<PreparedExternalSubtitleSource, Error>
    }

    public let traceID: String
    public private(set) var mediaKind: PlaybackMediaKind = .video
    private struct VideoRendererGraph {
        var renderer: AVSampleBufferVideoRenderer
        var sink: RendererInputSink
        var revision: UInt64
        var departingRenderer: AVSampleBufferVideoRenderer?
    }

    private let videoRendererGraphLock = NSLock()
    private var videoRendererGraph: VideoRendererGraph

    public var renderer: AVSampleBufferVideoRenderer {
        videoRendererGraphLock.withLock { videoRendererGraph.renderer }
    }

    var rendererSink: RendererInputSink {
        videoRendererGraphLock.withLock { videoRendererGraph.sink }
    }

    #if DEBUG
        func playbackSwitchRendererGraphIdentity() -> PlaybackSwitchRendererGraphIdentity {
            videoRendererGraphLock.withLock {
                PlaybackSwitchRendererGraphIdentity(
                    renderer: UInt64(UInt(
                        bitPattern: ObjectIdentifier(videoRendererGraph.renderer)
                    )),
                    departingRenderer: videoRendererGraph.departingRenderer.map {
                        UInt64(UInt(bitPattern: ObjectIdentifier($0)))
                    },
                    revision: videoRendererGraph.revision
                )
            }
        }
    #endif

    func adoptVideoRendererGraph(
        renderer: AVSampleBufferVideoRenderer,
        sink: RendererInputSink,
        departing departingRenderer: AVSampleBufferVideoRenderer
    ) -> UInt64 {
        let departingSink = videoRendererGraphLock.withLock { () -> RendererInputSink in
            let departingSink = videoRendererGraph.sink
            videoRendererGraph = VideoRendererGraph(
                renderer: renderer,
                sink: sink,
                revision: videoRendererGraph.revision &+ 1,
                departingRenderer: departingRenderer
            )
            return departingSink
        }
        departingSink.stopRenderingEventObservation()
        rendererStateLock.withLock {
            videoRendererStatus = "unknown"
            videoRendererError = nil
        }
        deliveryQueue.sync {
            lastDisplayedFrameIdentity = nil
            displayedFrameObservationCount = 0
            didRecordFormat = false
            #if DEBUG
                recordPlaybackSwitchRendererSample(
                    trigger: .graphChanged,
                    observesDisplayProgress: true
                )
            #endif
        }
        return graphRevision
    }

    func takeDepartingVideoRenderer() -> AVSampleBufferVideoRenderer? {
        videoRendererGraphLock.withLock {
            let departing = videoRendererGraph.departingRenderer
            videoRendererGraph.departingRenderer = nil
            return departing
        }
    }
    let audioRenderer: AVSampleBufferAudioRenderer
    let audioRendererSink: AudioRendererInputSink
    let synchronizer: AVSampleBufferRenderSynchronizer
    let debugStore = PlaybackDiagnosticsStore()
    lazy var activationObservation = PlaybackActivationObservation(
        session: self,
        reapplyConfiguration: activationReapplyVerificationConfiguration,
        reapplyHooks: activationReapplyVerificationHooks
    )

    var onStatusChange: (@Sendable (PlaybackStatus) -> Void)?
    var onDiagnosticsChange: (@Sendable (PlaybackDiagnostics) -> Void)?
    var onDeliveryContinuityChange: (@Sendable (
        PlaybackDeliveryContinuityObservation
    ) -> Void)?
    var onAcceptedVideoFormatRevisionChange: (@Sendable (UInt64) -> Void)?
    var onSubtitleCuesChange: (@Sendable ([PlaybackSubtitleCue]) -> Void)?
    var onSubtitleFrameChange: (@Sendable (PlaybackSubtitleFrame?) -> Void)?
    var onAudioSpectrumFrameChange: (@Sendable (AudioSpectrumFrame) -> Void)?
    var onAudioTrackSwitchRebuild: (@Sendable (
        PlaybackAudioTrackSwitchRebuildPhase
    ) -> Void)?
    let audioTrackSwitchRebuildLock = NSLock()
    var audioTrackSwitchRebuildTokenCounter: UInt64 = 0
    var pendingAudioTrackSwitchRebuildToken: UInt64?
    private let activeFailureContextLock = NSLock()
    private var storedActiveFailureContext: PlaybackCoreActiveFailureContext?

    var activeFailureContext: PlaybackCoreActiveFailureContext? {
        activeFailureContextLock.withLock { storedActiveFailureContext }
    }

    func publishFailureStatus(
        _ error: Error,
        context: PlaybackCoreActiveFailureContext
    ) {
        activeFailureContextLock.withLock {
            if storedActiveFailureContext == nil {
                storedActiveFailureContext = context
            }
        }
        onStatusChange?(.failed(error.localizedDescription))
    }

    #if DEBUG
        let playbackSwitchSampleSinkLock = NSLock()
        var playbackSwitchSampleSink: (any PlaybackSwitchRendererSampleSink)?
    #endif

    let provider: VideoSampleProvider
    let audioProvider: AudioSampleProvider
    let subtitleProvider: SubtitleProvider
    let mediaSourceInformationLoader: (any MediaSourceInformationLoading)?
    let sourceReadMeter: PlaybackSourceReadMeter?

    var sourceReadPending: Bool {
        sourceReadMeter?.hasPendingSourceRead ?? false
    }

    let demuxSession: FFmpegDemuxSession?
    let sourceReadObservationLock = NSLock()
    var sourceReadRateSampler: PlaybackSourceReadRateSampler
    let videoSampleFormatOverride = VideoSampleFormatOverride()
    var rendererFailureMonitor: RendererFailureMonitoring?
    let rendererFailureLock = NSLock()
    var acceptsRendererFailure = true

    /// Set once the system has flushed the video decoder, cleared when the
    /// reopen has restored it. A second report while it is set is ignored, so
    /// delivery is not stopped twice for one flush.
    let rendererFlushLock = NSLock()
    var rendererFlushPending = false

    func beginRendererFlushRecovery() -> Bool {
        rendererFlushLock.withLock {
            guard rendererFlushPending == false else { return false }
            rendererFlushPending = true
            return true
        }
    }

    func clearRendererFlushRecovery() {
        rendererFlushLock.withLock { rendererFlushPending = false }
    }

    let rendererRecoveryLock = NSLock()
    var rendererRecoveryTask: Task<Void, Error>?

    var needsVideoRendererRecovery: Bool {
        renderer.requiresFlushToResumeDecoding
            || rendererFlushLock.withLock { rendererFlushPending }
    }
    let videoTrackID: String
    let deliveryQueue = DispatchQueue(label: "PlaybackCore.sample-delivery")
    let audioDeliveryQueue = DispatchQueue(label: "PlaybackCore.audio-sample-delivery")
    let audioSpectrumAnalyzer = AudioSpectrumAnalyzer()
    let audioSpectrumFramesLock = NSLock()
    var audioSpectrumFrames: [AudioSpectrumFrame] = []
    let deliveryTaskLock = NSLock()
    let timelineProgressRecoveryLock = NSLock()
    var timelineProgressRecovery = PlaybackTimelineProgressRecovery()
    var deliveryContinuity = PlaybackDeliveryContinuity()
    let timelineProgressWatchdogQueue = DispatchQueue(
        label: "PlaybackCore.timeline-progress-watchdog"
    )
    var timelineProgressWatchdog: DispatchSourceTimer?
    var videoDeliveryTask: Task<Void, Never>?
    var videoDeliveryGeneration: UInt64 = 0
    var videoSampleDeliverySuspended = false
    var audioDeliveryTask: Task<Void, Never>?
    let firstVideoFrameDeadline: Duration

    var firstVideoFrameWaitStartedAt: ContinuousClock.Instant?
    let firstVideoFrameObservation: (@Sendable () -> Bool)?
    let firstVideoFrameLock = NSLock()
    var firstVideoFrameDeadlineTask: Task<Void, Never>?
    var firstVideoFrameDeadlineWaitsForPlay = false
    let pendingVideoSampleLock = NSLock()
    var pendingVideoSample: CMSampleBuffer?
    let videoFramesInFlightLock = NSLock()
    var videoFramesInFlight = RendererFramesInFlight()
    let decoderBootstrapLock = NSLock()
    var decoderBootstrapComplete = false
    var decoderBootstrapTargetSeconds: Double?
    var decoderBootstrapLastDecodeTimeSeconds: Double?
    var decoderBootstrapImmediateEnqueueCount: UInt64 = 0
    let prerollRequirementLock = NSLock()
    var prerollRequirement: PlaybackPrerollRequirement?
    let endStateLock = NSLock()
    var endState = EndState()
    var hasStartedTimeline = false
    var timeObserver: Any?
    var isClosed = false
    let closeLock = NSLock()
    var isClosing = false
    var isCloseFinished = false
    var closeCompletions: [@Sendable () -> Void] = []
    var diagnostics = PlaybackDiagnostics()
    var lastDiagnosticsSecond = -1
    private let acceptedVideoFormatLock = NSLock()
    private var acceptedVideoFormatStorage: CMFormatDescription?
    public internal(set) var acceptedVideoFormatDescription: CMFormatDescription? {
        get { acceptedVideoFormatLock.withLock { acceptedVideoFormatStorage } }
        set { acceptedVideoFormatLock.withLock { acceptedVideoFormatStorage = newValue } }
    }
    var didRecordFormat = false
    var timelineStartRate: Float = 1
    public private(set) var preferredPlaybackRate: Float = 1
    var sourceURL: URL?
    var sourceAsset: PlaybackAsset?
    var isResetting = false
    var mediaSessionRecord: MediaSessionRecord?
    var streamEpoch: UInt64 = 1
    var audioStreamEpoch: UInt64 = 1
    var formatRevision: UInt64 = 1
    var lastPublishedAcceptedVideoFormatRevision: UInt64?
    var sourceEventSequence: UInt64 = 0
    var lastSourceEventID = "none"
    var lastRecordedSampleEpoch: UInt64 = 0
    var requestedTimelineStart = CMTime.invalid
    var prerollCoveringPresentationTime: CMTime?
    var prerollFramesBeyondTarget = 0
    var pausedSeekAwaitsCoverage = false
    var isPrerolling = false
    var activeOperation: PlaybackOperationRecord?
    var flushCount: UInt64 = 0
    var graphRevision: UInt64 {
        videoRendererGraphLock.withLock { videoRendererGraph.revision }
    }
    var displayedFrameObservationCount: UInt64 = 0
    var videoPrerollDisplayBaseline: UInt64 = 0
    var lastForensicEpoch: UInt64 = 0
    let videoPrerollDisplayObservation: (@Sendable () -> Bool)?
    let videoRendererReadyObservation: (@Sendable () -> Bool)?
    let videoRendererDroppedCountObservation: (@Sendable () -> Int?)?
    var displayStallWindowStartHostSeconds: Double?
    var displayStallWindowDisplayedCount: UInt64?
    var displayStallWindowDroppedCount: Int?
    var displayStallWindowAcceptedCount: Int?
    let wedgeRecoveryLock = NSLock()
    var wedgeRecoveryRequested = false
    var wedgeRecoveryAttempts = 0
    var lastWedgeRecoveryHostSeconds: Double?
    var wedgeFailureReported = false
    var videoEnqueueLeadWindowMinSeconds: Double?
    var videoEnqueueGapWindowMaxSeconds: Double?
    var lastVideoEnqueueHostSeconds: Double?
    var videoDeliveryStartHostSeconds: Double?
    var sourceIsRemote = false
    var lateVideoEnqueueCount: UInt64 = 0
    var lastDisplayedFrameIdentity: UInt64?
    var stereoLayoutOverride: VideoStereoLayout?
    var projectionOverride: VideoProjectionOverride?
    var dynamicRangeOverride: VideoDynamicRangeOverride?
    var hasRequestedVideoData = false
    var sourceDescription: PlaybackSourceDescription?
    var hasAudio = false
    var audioSampleBufferCount: UInt64 = 0
    var cachedAudioReadyForMoreMediaData = false
    var cachedAudioHasSufficientMediaData = false
    var audioFrameCount: UInt64 = 0
    let audioTimestampOffsetLock = NSLock()
    var audioTimestampOffsetEpoch: UInt64 = 0
    var audioTimestampOffset: CMTime = .zero
    let audioDeliveryObservationLock = NSLock()
    var audioDeliveryObservationEpoch: UInt64 = 0
    var lastAudioDeliveryPresentationTime: CMTime?
    var audioDeliveryTimestampsMonotonic = true
    var audioDeliveryTimestampObservationCount: UInt64 = 0
    let videoPerformanceMetricsLock = NSLock()
    var videoPerformanceMetricsRequestInFlight = false
    let displayedPixelBufferProbeLock = NSLock()
    var displayedPixelBufferProbeInFlight = false
    let rendererStateLock = NSLock()
    var videoRendererStatus = "unknown"
    var videoRendererError: String?
    var audioRendererError: String?
    var lastRecordedAudioRendererStatus: String?
    var lastRecordedAudioRendererError: String?
    public internal(set) var selectedAudioStreamIndex: Int?
    public internal(set) var discStreamLanguages: [Int: String] = [:]
    public private(set) var availableAudioTracks: [PlaybackAudioTrack] = []
    let subtitleStateLock = NSLock()
    var subtitleState = SubtitleState()
    let externalSubtitlePreparationDeadline: Duration
    var lastReportedEmptySubtitleSecond: Int?
    var lastVideoPresentationSeconds: Double?
    var recentVideoFrameIntervals: [(start: Double, end: Double)] = []
    var lastReportedSubtitleClockSecond: Int?
    var lastAudioPresentationSeconds: Double?
    var lastReportedAudioClockSecond: Int?
    var lastReportedVideoClockSecond: Int?
    var lastReportedProducedSubtitleSecond: Int?
    let subtitlePublicationQueue = DispatchQueue(
        label: "PlaybackCore.subtitle-publication",
        qos: .userInitiated
    )
    let subtitlePublicationLock = NSLock()
    var subtitlePublicationTimer: DispatchSourceTimer?
    var startStallLimit: Duration = PlaybackBufferingPolicy.transportBoundStallLimit
    let sourceProgressLock = NSLock()
    var sourceProgressBytes: UInt64 = 0
    var sourceProgressInstant = ContinuousClock.now
    var lastAcceptedVideoSampleInstant = ContinuousClock.now
    var sourceProgressWatchdog: Task<Void, Never>?
    var videoDeliveryFinished = false
    let readinessLock = NSLock()
    var readinessState: PlaybackReadinessState = .loading
    var videoSamplesAccepted: UInt64 = 0
    let startObservationLock = NSLock()
    var startObservationInstant = ContinuousClock.now
    var startMilestones: [String: Double] = [:]
    var startFirstPresentationTimes: [String: Double] = [:]
    let logger = Logger(subsystem: "com.xiongzhipeng.PlaybackCore", category: "Playback")

    let attachFirstUnitEpochsLock = NSLock()
    var attachFirstUnitEpochs: [String: UInt64] = [:]

    let activationReapplyVerificationConfiguration:
        PlaybackActivationReapplyVerificationConfiguration
    let activationReapplyVerificationHooks: PlaybackActivationReapplyVerificationHooks

    var isCloseInProgress: Bool {
        closeLock.withLock { isClosing }
    }

    deinit {
        subtitlePublicationTimer?.cancel()
        subtitlePublicationTimer = nil
    }

    convenience init(traceID: String = UUID().uuidString) {
        let sourceReadMeter = PlaybackSourceReadMeter()
        let demuxSession = FFmpegDemuxSession(sourceReadMeter: sourceReadMeter)
        self.init(
            traceID: traceID,
            provider: FFmpegSampleProvider(
                sourceReadMeter: sourceReadMeter,
                demuxSession: demuxSession
            ),
            audioProvider: FFmpegAudioSampleProvider(
                sourceReadMeter: sourceReadMeter,
                demuxSession: demuxSession
            ),
            subtitleProvider: FFmpegSubtitleProvider(
                sourceReadMeter: sourceReadMeter,
                demuxSession: demuxSession
            ),
            mediaSourceInformationLoader: SystemMediaSourceInformationLoader(
                sourceReadMeter: sourceReadMeter,
                demuxSession: demuxSession
            ),
            sourceReadMeter: sourceReadMeter,
            demuxSession: demuxSession,
            rendererSink: nil
        )
    }

    init(
        traceID: String,
        provider: VideoSampleProvider,
        audioProvider: AudioSampleProvider = NoAudioSampleProvider(),
        subtitleProvider: SubtitleProvider = NoSubtitleProvider(),
        mediaSourceInformationLoader: (any MediaSourceInformationLoading)? = nil,
        sourceReadMeter: PlaybackSourceReadMeter? = nil,
        demuxSession: FFmpegDemuxSession? = nil,
        rendererSink: RendererInputSink? = nil,
        audioRendererSink: AudioRendererInputSink? = nil,
        rendererFailureMonitor: RendererFailureMonitoring? = nil,
        firstVideoFrameDeadline: Duration = .seconds(5),
        externalSubtitlePreparationDeadline: Duration = .seconds(30),
        firstVideoFrameObservation: (@Sendable () -> Bool)? = nil,
        videoPrerollDisplayObservation: (@Sendable () -> Bool)? = nil,
        videoRendererReadyObservation: (@Sendable () -> Bool)? = nil,
        videoRendererDroppedCountObservation: (@Sendable () -> Int?)? = nil,
        activationReapplyVerificationConfiguration:
            PlaybackActivationReapplyVerificationConfiguration = .processDefault,
        activationReapplyVerificationHooks: PlaybackActivationReapplyVerificationHooks = .init()
    ) {
        let initialRenderer = AVSampleBufferVideoRenderer()
        let initialAudioRenderer = AVSampleBufferAudioRenderer()
        let initialSynchronizer = AVSampleBufferRenderSynchronizer()
        self.traceID = traceID
        self.videoTrackID = "\(traceID).video.0"
        self.provider = provider
        self.audioProvider = audioProvider
        self.subtitleProvider = subtitleProvider
        self.mediaSourceInformationLoader = mediaSourceInformationLoader
        self.sourceReadMeter = sourceReadMeter
        self.demuxSession = demuxSession
        self.sourceReadRateSampler = PlaybackSourceReadRateSampler(
            startedAt: ProcessInfo.processInfo.systemUptime
        )
        self.firstVideoFrameDeadline = firstVideoFrameDeadline
        self.externalSubtitlePreparationDeadline = externalSubtitlePreparationDeadline
        self.firstVideoFrameObservation = firstVideoFrameObservation
        self.videoPrerollDisplayObservation = videoPrerollDisplayObservation
        self.videoRendererReadyObservation = videoRendererReadyObservation
        self.videoRendererDroppedCountObservation = videoRendererDroppedCountObservation
        self.activationReapplyVerificationConfiguration =
            activationReapplyVerificationConfiguration
        self.activationReapplyVerificationHooks = activationReapplyVerificationHooks
        initialSynchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        initialAudioRenderer.audioTimePitchAlgorithm = .timeDomain
        initialAudioRenderer.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
        #if os(visionOS)
        initialSynchronizer.intendedSpatialAudioExperience = .headTracked(
            .front,
            soundStageSize: .large
        )
        #endif
        audioRenderer = initialAudioRenderer
        synchronizer = initialSynchronizer
        videoRendererGraph = VideoRendererGraph(
            renderer: initialRenderer,
            sink: rendererSink ?? AVSampleBufferRendererInputSink(
                receiver: initialSynchronizer.sampleBufferReceiver(adding: initialRenderer)
            ),
            revision: 1,
            departingRenderer: nil
        )
        if let audioRendererSink {
            self.audioRendererSink = audioRendererSink
        } else {
            self.audioRendererSink = AVSampleBufferAudioRendererInputSink(
                receiver: initialSynchronizer.sampleBufferReceiver(adding: initialAudioRenderer)
            )
        }
        self.rendererFailureMonitor = rendererFailureMonitor
        PlaybackTrace.event(
            "session.init id=\(traceID) " +
            "renderer=\(PlaybackTrace.identity(initialRenderer)) synchronizer=\(PlaybackTrace.identity(initialSynchronizer))"
        )
        timeObserver = initialSynchronizer.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 10),
            queue: deliveryQueue
        ) { [weak self] time in
            #if DEBUG
                self?.recordPlaybackSwitchRendererSample(
                    trigger: .periodic,
                    observesDisplayProgress: true
                )
            #endif
            self?.updatePresentationStatus(at: time)
        }
        startSubtitlePublicationBeat()
        activationObservation.start()
        recordTimelineControlState()
    }

    func prepare(
        url: URL,
        contentSelection: PlaybackContentSelection = .file,
        asset: PlaybackAsset? = nil,
        startTime: CMTime = .zero,
        startsPaused: Bool = false,
        initialRate: Float? = nil,
        initialAudioSelection: PlaybackInitialAudioSelection? = nil,
        sourceTransport: PlaybackSourceTransport = .localFile,
        provenance: String = "appOpen",
        accessRequirement: String = "appAdapterManaged"
    ) async throws {
        PlaybackTrace.event(
            "session.prepare.begin id=\(traceID) start=\(startTime.seconds) paused=\(startsPaused)"
        )
        resetEndState(requiresAudio: false)
        resetFirstVideoFrameDeadline()
        resetDecoderBootstrap()
        let requestedRate = initialRate ?? 1
        preferredPlaybackRate = requestedRate > 0 ? requestedRate : 1
        firstVideoFrameDeadlineWaitsForPlay = startsPaused || requestedRate == 0
        timelineStartRate = startsPaused || requestedRate == 0
            ? 0
            : preferredPlaybackRate
        pausedSeekAwaitsCoverage = timelineStartRate == 0
            && startTime.isNumeric
            && startTime.seconds > 0
        sourceURL = url
        sourceAsset = asset
        sourceIsRemote = sourceTransport.isRemote
        beginStartObservation()
        try await demuxSession?.configureSource(
            transport: sourceTransport, selection: contentSelection
        )
        let loadedInformation: MediaSourceInformation?
        if let mediaSourceInformationLoader {
            loadedInformation = if demuxSession != nil {
                try await mediaSourceInformationLoader.load(from: url)
            } else {
                try? await mediaSourceInformationLoader.load(from: url)
            }
        } else {
            loadedInformation = nil
        }
        if let demuxSession, startTime.isNumeric, startTime.seconds > 0 {
            try demuxSession.seek(to: startTime.seconds)
        }
        let sourceInformation = loadedInformation?
            .fillingStreamLanguages(discStreamLanguages)
        if let sourceInformation {
            let description = PlaybackSourceDescription(
                epoch: demuxSession?.currentEpoch(),
                information: sourceInformation,
                audioTracks: sourceInformation.playbackAudioTracks,
                subtitleTracks: sourceInformation.playbackSubtitleTracks
            )
            sourceDescription = description
            let epoch = description.epoch.map(String.init) ?? "none"
            let streams = description.streamCount
            let audioCount = description.audioTracks.count
            let subtitleCount = description.subtitleTracks.count
            let summary = "source.description epoch=\(epoch) streams=\(streams)"
                + " audio=\(audioCount) subtitles=\(subtitleCount)"
            logger.info("\(summary, privacy: .public)")
        } else {
            sourceDescription = nil
        }
        if let sourceInformation {
            if let unsupported = sourceInformation.firstUnsupportedVideoStream {
                let unsupportedBits = unsupported.video?.bitsPerRawSample ?? 0
                let unsupportedSummary = "source.unsupported codec="
                    + "\(unsupported.codecName) bits=\(unsupportedBits)"
                logger.info("\(unsupportedSummary, privacy: .public)")
                throw CorePlaybackError.unsupportedVideoEncoding(
                    codec: unsupported.codecName,
                    bitsPerRawSample: unsupported.video?.bitsPerRawSample ?? 0
                )
            }
            mediaKind = sourceInformation.playbackMediaKind
            guard mediaKind != .unsupported else {
                throw CorePlaybackError.noPlayableMediaStream
            }
        } else {
            mediaKind = .video
        }
        var audioTrackFailure: Error?
        do {
            if let description = sourceDescription {
                availableAudioTracks = try await audioProvider.tracks(
                    in: url,
                    asset: asset,
                    description: description
                )
            } else if mediaSourceInformationLoader != nil {
                logger.info("source.description.fallback lane=audio reason=loaderReturnedNothing")
                availableAudioTracks = []
            } else {
                logger.info("source.description.fallback lane=audio reason=noLoader")
                availableAudioTracks = try await audioProvider.probeTracks(in: url, asset: asset)
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw error }
            availableAudioTracks = []
            audioTrackFailure = error
        }
        debugStore.recordAvailableAudioTracks(availableAudioTracks)
        if let initialAudioSelection {
            if let initialIndex = PlaybackAudioTrackMatcher.streamIndex(
                for: initialAudioSelection,
                in: availableAudioTracks
            ) {
                selectedAudioStreamIndex = initialIndex
                debugStore.emit(
                    mediaSessionID: traceID,
                    node: .videoTrackModel,
                    kind: "audioTrack.initialSelection",
                    outcome: .succeeded,
                    details: ["streamIndex": String(initialIndex)]
                )
            } else {
                debugStore.emit(
                    mediaSessionID: traceID,
                    node: .videoTrackModel,
                    kind: "audioTrack.initialSelectionUnresolved",
                    outcome: .failed,
                    details: ["tracks": String(availableAudioTracks.count)]
                )
            }
        }
        var subtitleTracks: [PlaybackSubtitleTrack] = []
        var subtitleTrackFailure: Error?
        do {
            if let description = sourceDescription {
                subtitleTracks = try await subtitleProvider.tracks(
                    in: url,
                    asset: asset,
                    description: description
                )
            } else if mediaSourceInformationLoader == nil {
                logger.info("source.description.fallback lane=subtitle reason=noLoader")
                subtitleTracks = try await subtitleProvider.probeTracks(in: url, asset: asset)
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw error }
            subtitleTracks = []
            subtitleTrackFailure = error
        }
        subtitleStateLock.withLock {
            subtitleState.availableTracks = subtitleTracks
            subtitleState.sourceURLByTrackID = [:]
            subtitleState.externalSourceIDByTrackID = [:]
            subtitleState.preparedExternalTracks = [:]
            for preparation in subtitleState.externalPreparations.values {
                preparation.task.cancel()
            }
            subtitleState.externalPreparationIDBySource = [:]
            subtitleState.pendingSelectionTrackID = nil
            subtitleState.selectedTrackID = nil
            subtitleState.cues = []
            subtitleState.frameRenderer = nil
            subtitleState.activeFrame = nil
            subtitleState.streamEpoch = 1
            subtitleState.selectionGeneration = 0
            subtitleState.suppressesActiveCues = false
            subtitleState.isClosed = false
            subtitleState.lastPublishedCueIDs = []
        }
        recordSubtitleState(at: synchronizer.currentTime())
        publishSubtitleCues(at: synchronizer.currentTime())
        debugStore.emit(
            mediaSessionID: traceID,
            node: .videoTrackModel,
            kind: "subtitle.tracks.available",
            outcome: .succeeded,
            details: ["count": String(subtitleTracks.count)]
        )
        if let subtitleTrackFailure {
            retireSubtitles(
                after: subtitleTrackFailure,
                node: .videoTrackModel,
                kind: "subtitleProvider.tracksFailed.videoContinues"
            )
        }
        if let audioTrackFailure {
            recordFailureVideoContinues(
                audioTrackFailure,
                node: .videoTrackModel,
                kind: "audioProvider.tracksFailed.videoContinues",
                recoverability: "audioTrackListUnavailableVideoContinues"
            )
        }
        requestedTimelineStart = startTime
        recordTimelineControlState()
        beginOperation(.open, targetTimeSeconds: startTime.seconds)
        let sourceRecord = MediaSourceRecord(
            locator: url,
            provenance: provenance,
            privacySafeSummary: url.lastPathComponent,
            accessRequirement: accessRequirement
        )
        let sessionRecord = MediaSessionRecord(
            mediaSessionID: traceID,
            source: sourceRecord,
            initialTimeSeconds: startTime.seconds,
            startsPaused: startsPaused,
            initialRate: initialRate ?? timelineStartRate,
            bluRayPlaylistID: contentSelection.bluRayPlaylistID
        )
        mediaSessionRecord = sessionRecord
        debugStore.recordSession(sessionRecord)
        debugStore.emit(
            mediaSessionID: traceID,
            node: .mediaSessionBinding,
            kind: "mediaSession.bound",
            outcome: .succeeded,
            details: ["source": url.lastPathComponent]
        )
        if mediaKind == .video {
            do {
                try await provider.prepare(
                    url: url,
                    asset: asset,
                    sourceInformation: sourceInformation,
                    startTime: startTime
                )
            } catch {
                recordFailure(error, node: .providerOpen, kind: "provider.openFailed")
                throw error
            }
        }
        do {
            try await openAudioAttachment(
                url: url,
                asset: asset,
                seconds: startTime.seconds,
                streamIndex: selectedAudioStreamIndex,
                reason: "open"
            )
            hasAudio = true
            if let info = audioProvider.info {
                selectedAudioStreamIndex = info.streamIndex
                debugStore.recordAudioTrack(AudioTrackRecord(
                    mediaSessionID: traceID,
                    audioTrackID: "\(traceID).audio.\(info.streamIndex)",
                    rawStreamIndex: info.streamIndex,
                    codecName: info.codecName,
                    sampleRate: info.sampleRate,
                    channelCount: info.channelCount,
                    selected: true
                ))
                debugStore.emit(
                    mediaSessionID: traceID,
                    node: .videoTrackModel,
                    kind: "audioTrack.selected",
                    outcome: .succeeded,
                    details: [
                        "streamIndex": String(info.streamIndex),
                        "codec": info.codecName,
                        "sampleRate": String(info.sampleRate),
                        "channels": String(info.channelCount)
                    ]
                )
            }
        } catch AudioSampleProviderError.noAudioStream {
            if mediaKind == .audioOnly {
                throw CorePlaybackError.noPlayableMediaStream
            }
            hasAudio = false
            debugStore.recordAudioTrack(nil)
            debugStore.emit(
                mediaSessionID: traceID,
                node: .videoTrackModel,
                kind: "audioTrack.none",
                outcome: .succeeded
            )
        } catch {
            if mediaKind == .audioOnly {
                recordFailure(error, node: .providerOpen, kind: "audioProvider.openFailed")
                throw error
            }
            retireAudio(
                after: error,
                node: .providerOpen,
                kind: "audioProvider.openFailed.videoContinues"
            )
        }
        resetAudioEndState(requiresAudio: hasAudio)
        recordAudioRendererState()
        diagnostics.durationSeconds = mediaKind == .audioOnly
            ? (sourceInformation?.durationSeconds ?? 0)
            : provider.info.durationSeconds
        diagnostics.nominalFrameRate = mediaKind == .audioOnly ? 0 : provider.info.nominalFrameRate
        let selectedStreamIndex = provider.info.selectedRawTrackMapping.value
            .flatMap { $0.hasPrefix("stream:") ? Int($0.dropFirst(7)) : nil }
        let videoStreams = sourceInformation?.streams.filter { $0.video != nil } ?? []
        let selectedVideoStream = videoStreams
            .first { $0.streamIndex == selectedStreamIndex }?.video
            ?? videoStreams.first?.video
        diagnostics.videoReorderDepth = selectedVideoStream?.reorderDepth ?? 0
        diagnostics.videoBitDepth = selectedVideoStream?.bitsPerRawSample ?? 0
        diagnostics.decodedBytesPerPixel = selectedVideoStream?.decodedBytesPerPixel ?? 0
        diagnostics.codecName = mediaKind == .audioOnly
            ? (audioProvider.info?.codecName ?? "audio")
            : provider.info.codecName
        diagnostics.isMVHEVC = mediaKind == .video && provider.info.isMVHEVC
        diagnostics.dolbyVisionProfile = sourceInformation?.dolbyVisionProfile ?? 0
        diagnostics.dolbyVisionCrossCompatibilityID =
            sourceInformation?.dolbyVisionCrossCompatibilityID ?? 0
        diagnostics.dolbyVisionHasEnhancementLayer =
            sourceInformation?.dolbyVisionHasEnhancementLayer ?? false
        diagnostics.trackFormatHasMasteringDisplayMetadata = mediaKind == .video
            && provider.info.trackFormatHasMasteringDisplayMetadata
        diagnostics.trackFormatHasContentLightLevelMetadata = mediaKind == .video
            && provider.info.trackFormatHasContentLightLevelMetadata
        if mediaKind == .audioOnly {
            logger.info("Prepared audio-only codec=\(self.diagnostics.codecName, privacy: .public) duration=\(self.diagnostics.durationSeconds, format: .fixed(precision: 3))s")
            PlaybackTrace.event(
                "session.prepare.end id=\(traceID) kind=audioOnly codec=\(diagnostics.codecName) " +
                "duration=\(diagnostics.durationSeconds)"
            )
            startRendererFailureMonitoring()
            return
        }
        let openSnapshot = ProviderOpenSnapshot(
            mediaSessionID: traceID,
            sourceSummary: url.lastPathComponent,
            providerKind: provider.info.providerKind,
            containerFormat: provider.info.containerFormat,
            durationSeconds: provider.info.durationSeconds,
            seekability: provider.info.seekability,
            selectedRawTrackMapping: provider.info.selectedRawTrackMapping,
            codecName: provider.info.codecName,
            codecTag: provider.info.codecTag,
            isMVHEVC: provider.info.isMVHEVC,
            dimensions: provider.info.dimensions,
            nominalFrameRate: provider.info.nominalFrameRate,
            timebase: provider.info.timebase,
            codecConfigurationSummary: provider.info.codecConfigurationSummary,
            formatSignaling: provider.info.formatSignaling
        )
        debugStore.recordProviderOpen(openSnapshot)
        debugStore.emit(
            mediaSessionID: traceID,
            node: .providerOpen,
            kind: "provider.opened",
            outcome: .succeeded,
            details: [
                "provider": provider.info.providerKind,
                "codec": provider.info.codecName,
                "codecTag": provider.info.codecTag,
                "dimensions": provider.info.dimensions
            ]
        )
        let trackRecord = VideoTrackRecord(
            mediaSessionID: traceID,
            videoTrackID: videoTrackID,
            rawSourceMapping: provider.info.selectedRawTrackMapping.value
                ?? provider.info.selectedRawTrackMapping.availability.rawValue,
            codecName: provider.info.codecName,
            sourceSnapshotID: openSnapshot.snapshotID,
            dimensions: provider.info.dimensions,
            nominalFrameRate: provider.info.nominalFrameRate,
            timebase: provider.info.timebase,
            formatSummary: "\(provider.info.codecTag) \(provider.info.dimensions)",
            selected: true
        )
        debugStore.recordVideoTrack(trackRecord)
        debugStore.emit(
            mediaSessionID: traceID,
            node: .videoTrackModel,
            kind: "videoTrack.selected",
            outcome: .succeeded,
            details: ["videoTrackID": videoTrackID]
        )

        logger.info("Prepared codec=\(self.diagnostics.codecName, privacy: .public) duration=\(self.diagnostics.durationSeconds, format: .fixed(precision: 3))s")
        PlaybackTrace.event(
            "session.prepare.end id=\(traceID) codec=\(diagnostics.codecName) " +
            "duration=\(diagnostics.durationSeconds)"
        )
        startRendererFailureMonitoring()
    }

    func start() throws {
        guard !isClosed else { return }
        let shouldStart = deliveryQueue.sync {
            guard !hasRequestedVideoData else { return false }
            hasRequestedVideoData = true
            return true
        }
        guard shouldStart else {
            PlaybackTrace.event("session.start.alreadyStarted id=\(traceID)")
            return
        }
        PlaybackTrace.event("session.start.begin id=\(traceID)")
        if mediaKind == .audioOnly {
            startAudioDelivery()
            startSourceProgressWatchdog()
            PlaybackTrace.event("session.start.end id=\(traceID) kind=audioOnly")
            return
        } else {
            do {
                try provider.start()
            } catch {
                recordFailure(error, node: .mediaEventStream, kind: "provider.startFailed")
                throw error
            }
        }
        if firstVideoFrameDeadlineWaitsForPlay == false {
            armFirstVideoFrameDeadline()
        }
        startVideoDelivery()
        startSourceProgressWatchdog()
        PlaybackTrace.event("session.start.end id=\(traceID)")
    }

    func playbackActivationHostTime() -> CMTime {
        CMTimeAdd(
            CMClockGetTime(CMClockGetHostTimeClock()),
            CMTime(seconds: 0.05, preferredTimescale: 1_000_000)
        )
    }

    func timelineControlStateRecord() -> PlaybackTimelineControlStateRecord {
        PlaybackTimelineControlStateRecord(
            isPrerolling: isPrerolling,
            hasStartedTimeline: hasStartedTimeline,
            timelineStartRate: timelineStartRate,
            requestedTimelineStartSeconds: numericSeconds(requestedTimelineStart)
        )
    }

    func recordTimelineControlState() {
        debugStore.recordTimelineControlState(timelineControlStateRecord())
    }

    func setRateAtHostTime(
        _ rate: Float,
        time: CMTime,
        reason: PlaybackTimelineControlReason = .activationReapply,
        capturedVideoDeliveryGeneration: UInt64? = nil
    ) {
        let hostTime = playbackActivationHostTime()
        let activationSequence = debugStore.beginTimelineRateActivation(
            reason: reason,
            mediaTimeSeconds: numericSeconds(time),
            hostTimeSeconds: numericSeconds(hostTime),
            currentVideoDeliveryGeneration: videoDeliveryGeneration,
            capturedVideoDeliveryGeneration: capturedVideoDeliveryGeneration,
            currentState: timelineControlStateRecord()
        )
        let continuityObservation = timelineProgressRecoveryLock.withLock {
            let continuityObservation = invalidateTimelineProgressRecoveryLocked()
            synchronizer.setRate(rate, time: time, atHostTime: hostTime)
            if rate > 0 {
                activateTimelineProgressRecoveryLocked(
                    requestedRate: rate,
                    applicationHostTime: hostTime
                )
            }
            return continuityObservation
        }
        if let continuityObservation {
            publishDeliveryContinuity(continuityObservation)
        }
        debugStore.recordTimelineRateActivationReturned(sequence: activationSequence)
        if rate > 0, let token = takePendingAudioTrackSwitchRebuildToken() {
            onAudioTrackSwitchRebuild?(.ended(token: token))
        }
    }

    func setTimelineStopped(
        reason: PlaybackTimelineControlReason,
        capturedVideoDeliveryGeneration: UInt64? = nil
    ) {
        let continuityObservation = timelineProgressRecoveryLock.withLock {
            let continuityObservation = invalidateTimelineProgressRecoveryLocked()
            synchronizer.rate = 0
            return continuityObservation
        }
        if let continuityObservation {
            publishDeliveryContinuity(continuityObservation)
        }
        debugStore.recordTimelineStop(
            reason: reason,
            mediaTimeSeconds: numericSeconds(synchronizer.currentTime()),
            currentVideoDeliveryGeneration: videoDeliveryGeneration,
            capturedVideoDeliveryGeneration: capturedVideoDeliveryGeneration,
            currentState: timelineControlStateRecord()
        )
    }

    func setTimelineStopped(
        at time: CMTime,
        reason: PlaybackTimelineControlReason,
        capturedVideoDeliveryGeneration: UInt64? = nil
    ) {
        let continuityObservation = timelineProgressRecoveryLock.withLock {
            let continuityObservation = invalidateTimelineProgressRecoveryLocked()
            synchronizer.setRate(0, time: time)
            return continuityObservation
        }
        if let continuityObservation {
            publishDeliveryContinuity(continuityObservation)
        }
        debugStore.recordTimelineStop(
            reason: reason,
            mediaTimeSeconds: numericSeconds(time),
            currentVideoDeliveryGeneration: videoDeliveryGeneration,
            capturedVideoDeliveryGeneration: capturedVideoDeliveryGeneration,
            currentState: timelineControlStateRecord()
        )
    }

    func setTimelineRateForDiscontinuity(
        _ rate: Float,
        at time: CMTime,
        reason: PlaybackTimelineControlReason
    ) {
        let activationSequence = rate > 0
            ? debugStore.beginTimelineRateActivation(
                reason: reason,
                mediaTimeSeconds: numericSeconds(time),
                hostTimeSeconds: nil,
                currentVideoDeliveryGeneration: videoDeliveryGeneration,
                capturedVideoDeliveryGeneration: nil,
                currentState: timelineControlStateRecord()
            )
            : nil
        let continuityObservation = timelineProgressRecoveryLock.withLock {
            let continuityObservation = invalidateTimelineProgressRecoveryLocked()
            synchronizer.setRate(rate, time: time)
            if rate > 0 {
                activateTimelineProgressRecoveryLocked(
                    requestedRate: rate,
                    applicationHostTime: CMClockGetTime(CMClockGetHostTimeClock())
                )
            }
            return continuityObservation
        }
        if let continuityObservation {
            publishDeliveryContinuity(continuityObservation)
        }
        if let activationSequence {
            debugStore.recordTimelineRateActivationReturned(
                sequence: activationSequence
            )
        } else {
            debugStore.recordTimelineStop(
                reason: reason,
                mediaTimeSeconds: numericSeconds(time),
                currentVideoDeliveryGeneration: videoDeliveryGeneration,
                capturedVideoDeliveryGeneration: nil,
                currentState: timelineControlStateRecord()
            )
        }
    }

    func armTimelineProgressRecoveryForCurrentMapping() {
        guard timelineStartRate > 0 else { return }
        let continuityObservation = timelineProgressRecoveryLock.withLock {
            let continuityObservation = invalidateTimelineProgressRecoveryLocked()
            activateTimelineProgressRecoveryLocked(
                requestedRate: timelineStartRate,
                applicationHostTime: CMClockGetTime(CMClockGetHostTimeClock())
            )
            return continuityObservation
        }
        if let continuityObservation {
            publishDeliveryContinuity(continuityObservation)
        }
    }

    func invalidateTimelineProgressRecovery(caller: String = #function) {
        let continuityObservation = timelineProgressRecoveryLock.withLock {
            invalidateTimelineProgressRecoveryLocked(caller: caller)
        }
        if let continuityObservation {
            publishDeliveryContinuity(continuityObservation)
        }
    }

    private func activateTimelineProgressRecoveryLocked(
        requestedRate: Float,
        applicationHostTime: CMTime,
        caller: String = #function
    ) {
        let run = timelineProgressRecovery.activate(
            requestedRate: requestedRate,
            applicationHostTime: applicationHostTime,
            videoStreamEpoch: streamEpoch,
            audioStreamEpoch: audioStreamEpoch
        )
        PlaybackTrace.event(
            "session.watchdog.activated id=\(traceID) run=\(run.generation) by=\(caller)"
        )
        deliveryContinuity.activate(run)
        let timer = DispatchSource.makeTimerSource(queue: timelineProgressWatchdogQueue)
        timer.schedule(
            deadline: .now() + .milliseconds(500),
            repeating: .milliseconds(500)
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            PlaybackTrace.event("session.watchdog.timer id=\(traceID) run=\(run.generation)")
            deliveryQueue.async { [weak self] in
                self?.receiveTimelineProgressWatchdogTick(run: run)
            }
        }
        timelineProgressWatchdog = timer
        timer.resume()
    }

    private func invalidateTimelineProgressRecoveryLocked(
        caller: String = #function
    ) -> PlaybackDeliveryContinuityObservation? {
        if let run = timelineProgressRecovery.currentRun {
            PlaybackTrace.event(
                "session.watchdog.invalidated id=\(traceID) run=\(run.generation) by=\(caller)"
            )
        }
        timelineProgressRecovery.invalidate()
        let continuityObservation = deliveryContinuity.invalidate()
        timelineProgressWatchdog?.setEventHandler {}
        timelineProgressWatchdog?.cancel()
        timelineProgressWatchdog = nil
        return continuityObservation
    }

    func play(armingFirstVideoFrameDeadline: Bool = true) throws {
        try admitTimelineControl(.play)
        firstVideoFrameDeadlineWaitsForPlay = false
        if armingFirstVideoFrameDeadline {
            armFirstVideoFrameDeadline()
        }
        activationObservation.invalidateReapplyVerification(outcome: .invalidatedByRateChange)
        beginOperation(.play, targetRate: preferredPlaybackRate)
        timelineStartRate = preferredPlaybackRate
        let resumeTime = synchronizer.currentTime()
        setRateAtHostTime(
            preferredPlaybackRate,
            time: resumeTime,
            reason: .play
        )
        recordAudioRateActivation(rate: preferredPlaybackRate, time: resumeTime, reason: "play")
        updateLifecycle(.playing)
        recordRendererState(at: currentTime())
        debugStore.emit(
            mediaSessionID: traceID,
            node: .rendererInputCoordination,
            kind: "control.play.completed",
            outcome: .succeeded
        )
        finishActiveOperation(.completed)
        onStatusChange?(.playing)
    }

    func pause() throws {
        try admitTimelineControl(.pause)
        activationObservation.invalidateReapplyVerification(outcome: .invalidatedByPause)
        beginOperation(.pause, targetRate: 0)
        timelineStartRate = 0
        setTimelineStopped(reason: .pause)
        cancelFirstVideoFrameDeadline()
        updateLifecycle(.paused)
        recordRendererState(at: currentTime())
        debugStore.emit(
            mediaSessionID: traceID,
            node: .rendererInputCoordination,
            kind: "control.pause.completed",
            outcome: .succeeded
        )
        finishActiveOperation(.completed)
        publishDiagnostics(at: synchronizer.currentTime(), force: true)
        onStatusChange?(.paused)
    }

    func setRate(_ rate: Float) throws {
        guard rate.isFinite, rate >= 0 else {
            rejectControl(.setRate, reason: "invalidRate", targetRate: rate)
            throw PlaybackControlError.invalidRate(rate)
        }
        try admitTimelineControl(.setRate, targetRate: rate)
        activationObservation.invalidateReapplyVerification(outcome: .invalidatedByRateChange)
        beginOperation(.setRate, targetRate: rate)
        if rate > 0 {
            preferredPlaybackRate = rate
            if mediaSessionRecord?.lifecycle == .ended {
                finishActiveOperation(.completed)
                return
            }
        }
        timelineStartRate = rate
        if rate > 0 {
            let rateChangeTime = synchronizer.currentTime()
            setRateAtHostTime(rate, time: rateChangeTime, reason: .rateChange)
            recordAudioRateActivation(rate: rate, time: rateChangeTime, reason: "setRate")
        } else {
            setTimelineStopped(reason: .rateChange)
        }
        let lifecycle: PlaybackLifecycle = rate == 0 ? .paused : .playing
        updateLifecycle(lifecycle)
        recordRendererState(at: currentTime())
        debugStore.emit(
            mediaSessionID: traceID,
            node: .rendererInputCoordination,
            kind: "control.setRate.completed",
            outcome: .succeeded,
            details: ["rate": String(rate)]
        )
        finishActiveOperation(.completed)
        onStatusChange?(rate == 0 ? .paused : .playing)
    }

}
