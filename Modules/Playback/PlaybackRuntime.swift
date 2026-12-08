import AVFoundation
import CoreMedia
import CoreGraphics
import Foundation
import MediaSource
import Observation
import OSLog
import PlaybackCore

@Observable
@MainActor
public final class PlaybackTimelineState {
    public fileprivate(set) var playbackPosition = PlaybackModel.PlaybackPosition(seconds: 0, duration: 0)
    @ObservationIgnored private var latestPosition = PlaybackModel.PlaybackPosition(seconds: 0, duration: 0)

    public init() {}

    public func peekPosition() -> PlaybackModel.PlaybackPosition {
        latestPosition
    }

    fileprivate func update(_ next: PlaybackModel.PlaybackPosition) {
        latestPosition = next
        guard playbackPosition != next else { return }
        playbackPosition = next
    }
}

@Observable
@MainActor
public final class PlaybackTelemetryState {
    public fileprivate(set) var diagnostics = PlaybackDiagnostics()

    public init() {}

    fileprivate func update(_ next: PlaybackDiagnostics) {
        diagnostics = next
    }

    fileprivate func setCurrentSeconds(_ seconds: Double) {
        diagnostics.currentSeconds = seconds
    }
}

@Observable
@MainActor
public final class PlaybackSpectrumState {
    public fileprivate(set) var frame: AudioSpectrumFrame = .silent

    public init() {}

    fileprivate func update(_ next: AudioSpectrumFrame) {
        frame = next
    }
}

#if DEBUG
private final class PlaybackSwitchRendererSampleForwarder:
    PlaybackSwitchRendererSampleSink,
    @unchecked Sendable {
    private let byteStreamHandle: MediaByteStreamHandle?
    private let handler: @Sendable (
        PlaybackSwitchRendererSample,
        MediaByteStreamDebugCounters?
    ) -> Void

    init(
        byteStreamHandle: MediaByteStreamHandle?,
        handler: @escaping @Sendable (
            PlaybackSwitchRendererSample,
            MediaByteStreamDebugCounters?
        ) -> Void
    ) {
        self.byteStreamHandle = byteStreamHandle
        self.handler = handler
    }

    func recordPlaybackSwitchRendererSample(_ sample: PlaybackSwitchRendererSample) {
        handler(sample, byteStreamHandle?.debugCounters())
    }
}
#endif

@MainActor
private final class CloseSettlement {
    enum Outcome {
        case closed
        case overran
    }

    private var outcome: Outcome?
    private var continuation: CheckedContinuation<Outcome, Never>?

    var isSettled: Bool { outcome != nil }

    func wait() async -> Outcome {
        if let outcome { return outcome }
        precondition(continuation == nil)
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func settle(_ value: Outcome) {
        guard outcome == nil else { return }
        outcome = value
        let continuation = continuation
        self.continuation = nil
        continuation?.resume(returning: value)
    }
}

struct PlaybackPresentationSurfacePixelIdentity: Equatable {
    let technicalSessionID: String?
    let videoComponentRevision: UInt64
    let streamEpoch: UInt64?
}

@MainActor
@Observable
public final class PlaybackRuntime: PlaybackRuntimeControlling {
    #if DEBUG
    public enum DebugPresentationSettlementFault: String, Sendable {
        case timeout = "settlement-timeout"
    }
    #endif

    public enum PresentationState: Sendable, Equatable {
        case hidden
        case placeholder
        case videoVisible
        case audioVisible
    }

    public enum SessionLifecycleEvent: Equatable, Sendable {
        case activated(id: String)
        case replaced(previousID: String, currentID: String)
        case ended(id: String)
    }

    public enum TechnicalSessionReplacementStage: String, Sendable, Equatable {
        case inactive
        case retiringSource
        case openingReplacement
        case installingRenderer
        case restoringAudioTrack
        case restoringSubtitleTrack
        case completed
        case failed
    }

    public enum RuntimeError: LocalizedError {
        case noSession
        case sourceAccessUnavailable
        case unableToOpenFile
        case playerWindowBusy
        case rendererConsumerBusy(PlaybackPresentation)
        case rendererTransferPending
        case mediaSessionChanged
        case presentationDidNotSettle(PlaybackPresentation)
        case spatialPlaybackTransportUnavailable(ProductPlaybackLifecycle)
        case rendererGraphPlaybackDidNotAdvance(RendererGraphPlaybackContinuity)
        case audioOnlyRequiresWindowPresentation

        public var errorDescription: String? {
            switch self {
            case .noSession:
                "No PlaybackCore media session is active."
            case .sourceAccessUnavailable:
                "The original media source is no longer available. Choose it again to restore access."
            case .unableToOpenFile:
                "Unable to open this file."
            case .playerWindowBusy:
                "The player window is presenting another session."
            case .rendererConsumerBusy(let presentation):
                "The \(presentation.rawValue) RealityView still owns the active video renderer."
            case .rendererTransferPending:
                "The video renderer is being prepared for another RealityView."
            case .mediaSessionChanged:
                "The media session changed before the operation completed."
            case .presentationDidNotSettle(let presentation):
                "The replacement playback session did not settle in the \(presentation.rawValue) presentation."
            case .spatialPlaybackTransportUnavailable(let lifecycle):
                "Playback cannot be paused or resumed while it is \(String(describing: lifecycle))."
            case .rendererGraphPlaybackDidNotAdvance(let condition):
                "The video renderer did not prove continuous playback: \(condition.rawValue)."
            case .audioOnlyRequiresWindowPresentation:
                "Audio-only playback is available in the window presentation only."
            }
        }
    }

    public private(set) var residency: PlaybackResidency = .browsing {
        didSet { refreshDisplayCriteria() }
    }
    public private(set) var lifecycle: PlaybackStatus = .idle

    /// Bumped on every return to the foreground. The system can tear the
    /// presentation surface down while the app is away and rebuild it on
    /// return; a view that owns the surface has to re-attach to the rebuilt one,
    /// and nothing else observable changes when that happens.
    public private(set) var foregroundReturnRevision: UInt64 = 0

    public func noteForegroundReturn() {
        foregroundReturnRevision &+= 1
    }
    @ObservationIgnored public let timelineState = PlaybackTimelineState()
    @ObservationIgnored public let telemetryState = PlaybackTelemetryState()
    @ObservationIgnored public let spectrumState = PlaybackSpectrumState()
    public private(set) var playbackPosition: PlaybackModel.PlaybackPosition {
        get { timelineState.playbackPosition }
        set { timelineState.update(newValue) }
    }
    public private(set) var currentPlaybackSpeed = PlaybackModel.PlaybackSpeed.default
    public private(set) var currentLaunchRequest: PlaybackLaunchRequest?
    public var currentPlaybackURL: URL? { currentLaunchRequest?.url }
    /// The session whose samples come from outside PlaybackCore, when the player
    /// window presents one. Such a session has no launch request and no media
    /// controls; it holds the renderer and the presentation only.
    public private(set) var externalVideoSessionID: String?

    public var isStreamingPlayback: Bool { externalVideoSessionID != nil }

    public private(set) var externalVideoInformation: StreamingPlaybackInformation?

    public func setExternalVideoInformation(
        _ information: StreamingPlaybackInformation?
    ) {
        externalVideoInformation = information
    }
    public var externalVideoSessionDidEnd: (() -> Void)?
    /// Rebuilds the renderer graph of an externally driven session for a
    /// presentation root that cannot reuse the current graph. The session's owner
    /// returns the renderer its session now feeds, or nil when it cannot rebuild.
    public var externalVideoRendererRebuild: (() -> PlaybackExternalVideoRenderer?)?
    public private(set) var prefetchedMetadata: PlaybackMediaMetadata?
    public var overview: String? { prefetchedMetadata?.overview }
    public private(set) var presentationState: PresentationState = .hidden
    public private(set) var loadingState = PlaybackLoadingState.none
    public let displayCriteria = PlaybackDisplayCriteria()

    /// Streaming sessions present their own frames, so they feed display mode
    /// requests through the same channel the media player uses.
    public func requestStreamDisplayCriteria(
        frameRate: Double,
        hdr: Bool,
        width: Int,
        height: Int
    ) {
        displayCriteria.updateStream(frameRate: frameRate, hdr: hdr, width: width, height: height)
    }

    public func clearStreamDisplayCriteria() {
        displayCriteria.clear()
    }
    public private(set) var diagnostics: PlaybackDiagnostics {
        get { telemetryState.diagnostics }
        set { telemetryState.update(newValue) }
    }
    public private(set) var resolvedMediaProfile: PlaybackModel.MediaProfile?
    public private(set) var resolvedLightSpillGamma: Float = 1
    public private(set) var resolvedUnmetCapabilities: [UnmetCapability] = []
    public private(set) var isDiagnosticsStalled = false
    @ObservationIgnored private var resolvedVideoBitDepth: Int = 0
    @ObservationIgnored private var observedDisplayedPixelFormat: OSType?
    public private(set) var availableAudioTracks: [PlaybackModel.AudioTrack] = []
    public private(set) var currentAudioTrackID: String?
    public private(set) var availableSubtitleTracks: [PlaybackModel.SubtitleTrack] = []
    public private(set) var currentSubtitleTrackID: String?
    public private(set) var activeSubtitleCues: [PlaybackSubtitleCue] = []
    public private(set) var activeSubtitleFrame: PlaybackSubtitleFrame?
    public private(set) var activeSessionID: String?
    public private(set) var activeTechnicalSessionID: String?
    public private(set) var actualPlaybackSeconds: Double = 0
    public private(set) var didEndNaturally = false
    public private(set) var mediaFormatIsKnown = false
    public private(set) var mediaKind: PlaybackMediaKind = .video
    public private(set) var audioSpectrumFrame: AudioSpectrumFrame {
        get { spectrumState.frame }
        set { spectrumState.update(newValue) }
    }
    var videoRendererIsPublished = false
    public private(set) var attachedPresentation: PlaybackPresentation?
    public var attachedRealityViewID: String? { attachment?.realityViewID }
    public private(set) var firstAttachedPresentationForActiveTechnicalSession:
        PlaybackPresentation?
    public private(set) var rendererConsumerPresentation: PlaybackPresentation?
    public private(set) var rendererConsumerEntityID: String?
    public private(set) var videoComponentRevision: UInt64 = 0
    public private(set) var boundVideoComponentRevision: UInt64?
    public private(set) var rendererPixelVideoComponentRevision: UInt64?
    public private(set) var rendererPixelStreamEpoch: UInt64?
    public private(set) var effectiveVideoFormatRevision: UInt64?
    public private(set) var technicalSessionFormatReplacementIsPending = false
    public private(set) var technicalSessionReplacementStage =
        TechnicalSessionReplacementStage.inactive
    @ObservationIgnored private var sharedSurfaceGestureController: PlaybackSurfaceGestureController?
    @ObservationIgnored private var surfaceTransportIntent = PlaybackSurfaceTransportIntent()
    @ObservationIgnored private var surfaceTransportTask: Task<Void, Never>?
    @ObservationIgnored private var surfaceTransportTaskID: UUID?
    @ObservationIgnored private var surfaceSeekPreviewActive = false
    @ObservationIgnored private var deferredNaturalEndSessionID: String?
    public private(set) var seekIsInProgress = false
    private var heldPositionSeconds: Double?
    public private(set) var userVisibleIssue: PlaybackUserVisibleIssue?
    public var liveTechnicalSessionCount: Int {
        rendererTransferCoordinator.liveTechnicalSessionCount
            + (openingTechnicalSessionDriver?.liveTechnicalSessionCount ?? 0)
    }
    public var retiringTechnicalSessionCount: Int {
        rendererTransferCoordinator.retiringTechnicalSessionCount
            + (openingTechnicalSessionDriver?.retiringTechnicalSessionCount ?? 0)
    }

    public var onPlaybackEnded: (() -> Void)?
    public var onResumeHealingRequired: (@MainActor () -> Bool)?

    /// Awaited before a resume touches the source. The bridge that serves it is
    /// rebuilt after the app comes back from suspension, and a resume that runs
    /// first reads the bridge that was torn down while the app was away.
    public var onAwaitSourceReady: (@MainActor () async -> Void)?
    public var onMediaProfileResolved: ((PlaybackLaunchRequest, PlaybackModel.MediaProfile) -> Void)?
    public var onPlaybackObservation: ((PlaybackRuntimeObservation) -> Void)?
    public private(set) var observationGeneration: UInt64 = 0
    @ObservationIgnored
    private var sessionLifecycleHandler: ((SessionLifecycleEvent) -> Void)?
    @ObservationIgnored
    private var resumeTask: Task<Void, Never>?
    @ObservationIgnored
    private var resumeHealingArmed = false
    @ObservationIgnored
    private var externalSubtitleSourcesByID: [String: ResolvedExternalSubtitleSource] = [:]
    @ObservationIgnored
    private var externalSubtitleTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    private var externalSubtitleDiscoveryTask: Task<Void, Never>?
    @ObservationIgnored
    private var externalSubtitleDiscoveryCompleted = false
    @ObservationIgnored
    private var externalSubtitleTaskEpoch: UInt64 = 0
    @ObservationIgnored
    private var failedExternalSubtitleSourceIDs: Set<String> = []
    @ObservationIgnored
    private var subtitleSelectionIntent = SubtitleSelectionIntent()
    #if DEBUG
        @ObservationIgnored
        private var seekGate: (@MainActor () async -> Void)?
        @ObservationIgnored
        private var playbackSwitchSampleHandler: (@Sendable (
            PlaybackSwitchRendererSample,
            MediaByteStreamDebugCounters?
        ) -> Void)?
        @ObservationIgnored
        private var playbackFormatSwitchHandler: (() -> Void)?
        @ObservationIgnored
        public private(set) var debugPendingPresentationSettlementFault:
            DebugPresentationSettlementFault?
    #endif

    public var hasActivePlaybackRequest: Bool {
        currentLaunchRequest != nil || externalVideoSessionID != nil
    }
    public var productLifecycle: ProductPlaybackLifecycle {
        switch lifecycle {
        case .idle: .idle
        case .loading: .loading
        case .ready: .ready
        case .playing: .playing
        case .paused: .paused
        case .ended: endedRecoveryInFlight ? .paused : .ended
        case .failed: .failed
        }
    }
    public var canPresentControls: Bool { currentLaunchRequest != nil }
    public var canEnterSpatialPresentation: Bool {
        guard currentLaunchRequest != nil || externalVideoSessionID != nil,
              activeSessionID != nil,
              mediaKind == .video,
              renderer != nil,
              attachedPresentation != nil,
              presentationState == .videoVisible,
              userVisibleIssue?.interruptsPlayback != true else { return false }
        switch lifecycle {
        case .ready, .playing, .paused, .ended:
            return true
        case .idle, .loading, .failed:
            return false
        }
    }
    public var effectiveStereoLayout: PlaybackModel.StereoLayout {
        return selectedStereoLayout
    }
    public var unmetCapabilities: [UnmetCapability] {
        resolvedUnmetCapabilities
    }
    public var activeMediaFormatProvenance: MediaFormatProvenance {
        usesSourceFormat ? .source : .userOverride
    }
    public var dolbyVisionFallbackIsEnabled: Bool {
        usesDolbyVisionFallback
    }
    public var dolbyVisionFallbackIsAvailable: Bool {
        guard let dolbyVision = displayMediaProfile?.dolbyVision else { return false }
        return dolbyVision.offersUserSelectableFallback
    }
    public var acceptedRendererProjectionKind: String? {
        guard activeSessionID != nil else { return nil }
        return rendererTransferCoordinator.debugSnapshot()?
            .lastAcceptedRendererInput?
            .formatSignaling?.projectionKind.value
    }
    public var effectiveMediaFormatInterpretation: EffectiveMediaFormatInterpretation {
        let source = MediaFormatInterpreter.sourceFormat(
            contentKind: sourceVideoContentKind,
            stereoLayout: sourceStereoLayout
        )
        let formatOverride: MediaFormat? = usesSourceFormat
            ? nil
            : MediaFormatInterpreter.mediaFormat(
                projection: selectedProjectionType,
                horizontalFieldOfViewDegrees: selectedHorizontalFieldOfViewDegrees,
                stereoLayout: selectedStereoLayout,
                usesDolbyVisionFallback: usesDolbyVisionFallback
            )
        return MediaFormatInterpretationResolver.resolve(
            source: source,
            override: formatOverride
        )
    }
    public private(set) var sourceVideoContentKind: PlaybackModel.SourceVideoContentKind = .rectilinear
    public var sourceMediaFormatSummary: String {
        "\(sourceVideoContentKind.displayName) · \(MediaFormatInterpreter.stereoLayoutDisplayName(sourceStereoLayout))"
    }
    public var effectiveContentIsPanoramic: Bool {
        usesSourceFormat
            ? sourceVideoContentKind.isPanoramic
            : selectedProjectionType.isPanoramic
    }
    public var requestsSpatialVideoMode: Bool {
        usesSourceFormat && sourceVideoContentKind == .spatialVideo
    }
    public var displayMediaProfile: PlaybackModel.MediaProfile? {
        resolvedMediaProfile ?? prefetchedMetadata?.mediaProfile
    }
    public var displayFileSizeInBytes: Int64? { prefetchedMetadata?.fileSizeInBytes }
    public var isHDRContent: Bool { displayMediaProfile?.hdrType != .sdr }

    public var isWaitingForData: Bool {
        productLifecycle == .loading || isDiagnosticsStalled
    }

    public func setObservedDisplayedPixelFormat(_ format: OSType?) {
        guard observedDisplayedPixelFormat != format else { return }
        observedDisplayedPixelFormat = format
        refreshResolvedLightSpillGamma()
    }

    private let audioSessionLifecycle: PlaybackAudioSessionLifecycle
    let rendererTransferCoordinator = RendererTransferCoordinator()
    private let logger = Logger(subsystem: "app.enchron", category: "PlaybackRuntime")
    private let signposter: OSSignposter
    @ObservationIgnored
    private var openingTechnicalSessionDriver: PlaybackMediaSessionDriver?
    private var attachment: Attachment?
    private var generation = 0
    var selectedProjectionType: MediaFormatInterpreter.Projection = .flat
    var selectedHorizontalFieldOfViewDegrees: Int?
    private var selectedStereoLayout: PlaybackModel.StereoLayout = .mono
    private var usesDolbyVisionFallback = false
    private var sourceStereoLayout: PlaybackModel.StereoLayout = .mono
    private var sourceMediaFormatIsCaptured = false
    private var usesSourceFormat = true
    private var displayedImageGeneration = 0
    private var endedRecoveryInFlight = false
    private var lastResolvedProfile: PlaybackModel.MediaProfile?
    private var closingTask: Task<Void, Never>?
    private var closingSettlement: CloseSettlement?
    private var playbackHost = PlaybackHost.window
    private var startsWhenAttached = false
    private var playbackVolume: Float = 1
    private var playbackMuted = false
    private var technicalSessionMediaFormatInterpretation: EffectiveMediaFormatInterpretation?
    private var actualPlaybackAccumulator = ActualPlaybackAccumulator()
    private var seekIntentGeneration: UInt64 = 0
    private var pendingFrameStepDelta = 0
    private var frameStepTask: Task<Void, Never>?
    private var frameStepGeneration: UInt64 = 0
    private var activeSourceReadFailureSequence: UInt64 = 0
    private var loadingStateMachine = PlaybackLoadingStateMachine()
    @ObservationIgnored
    var seekIndicationDelay = PlaybackSeekIndicationDelay.duration
    static let recoveryVerificationTimeout: Duration = .seconds(12)
    @ObservationIgnored
    private var seekIndicationTask: Task<Void, Never>?
    @ObservationIgnored
    private var audioTrackSwitchRebuildToken: UInt64 = 0
    @ObservationIgnored
    private var audioTrackSwitchRebuildStartedAtMillis: UInt64?
    @ObservationIgnored
    private var audioTrackSwitchRebuildTimeoutTask: Task<Void, Never>?

    private struct Attachment {
        let entityID: String
        let realityViewID: String
        let presentation: PlaybackPresentation
    }

    init(
        openingDriver: PlaybackMediaSessionDriver,
        audioSessionLifecycle: PlaybackAudioSessionLifecycle
    ) {
        openingTechnicalSessionDriver = openingDriver
        self.audioSessionLifecycle = audioSessionLifecycle
        self.signposter = OSSignposter(logger: logger)
        bindDriverCallbacks(to: openingDriver)
    }

    private func bindDriverCallbacks(to driver: PlaybackMediaSessionDriver) {
        driver.bindCallbacks(
            .init(
                onStatusChange: { [weak self, weak driver] status in
                    guard let self, let driver else { return }
                    receive(status, from: driver)
                },
                onDiagnosticsChange: { [weak self] diagnostics in
                    self?.receive(diagnostics)
                },
                onDeliveryContinuityChange: { [weak self, weak driver] observation in
                    guard let self, let driver else { return }
                    receive(observation, from: driver)
                },
                onAcceptedVideoFormatRevisionChange: { [weak self, weak driver] revision in
                    guard let self,
                          effectiveVideoFormatRevision.map({ revision >= $0 }) ?? true else {
                        return
                    }
                    if usesSourceFormat, let snapshot = driver?.debugSnapshot() {
                        publishSourceMediaFormat(
                            MediaFormatInterpreter.sourceFormat(
                                from: snapshot.mediaFormatSignaling
                            ),
                            isCaptured: snapshot.providerOpen != nil
                                || snapshot.lastVideoSample != nil
                        )
                    }
                    effectiveVideoFormatRevision = revision
                },
                onSubtitleCuesChange: { [weak self, weak driver] cues in
                    guard let self, let driver,
                          rendererTransferCoordinator.isActive(driver) else { return }
                    refreshSubtitleTracks()
                    activeSubtitleCues = cues
                },
                onSubtitleFrameChange: { [weak self, weak driver] frame in
                    guard let self, let driver,
                          rendererTransferCoordinator.isActive(driver) else { return }
                    refreshSubtitleTracks()
                    activeSubtitleFrame = frame
                },
                onAudioSpectrumFrameChange: { [weak self] frame in
                    guard let self, self.mediaKind == .audioOnly else { return }
                    audioSpectrumFrame = frame
                },
                onAudioTrackSwitchRebuild: { [weak self, weak driver] phase in
                    guard let self, let driver,
                          rendererTransferCoordinator.isActive(driver) else { return }
                    switch phase {
                    case .began(let targetSeconds, let token):
                        beginAudioTrackSwitchIndication(
                            targetSeconds: targetSeconds,
                            token: token
                        )
                    case .ended(let token):
                        endAudioTrackSwitchIndication(token: token)
                    }
                }
            )
        )
    }

    public func prepareForPlayback(_ request: PlaybackLaunchRequest) {
        deferredNaturalEndSessionID = nil
        sharedSurfaceGestureController?.cancel()
        audioTrackSwitchRebuildTimeoutTask?.cancel()
        audioTrackSwitchRebuildTimeoutTask = nil
        audioTrackSwitchRebuildToken = 0
        seekIntentGeneration &+= 1
        seekIsInProgress = false
        surfaceTransportTask?.cancel()
        surfaceTransportTask = nil
        surfaceTransportTaskID = nil
        surfaceTransportIntent.clear()
        surfaceSeekPreviewActive = false
        resumeHealingArmed = false
        SurfaceInputProbes.record(
            "rendererOwnership.prepareForPlayback source=\(request.displayName)"
                + " holder=\(rendererConsumerPresentation?.rawValue ?? "none")"
                + "/\(Self.probeEntity(rendererConsumerEntityID))"
                + " renderer=\(renderer == nil ? "none" : "present")",
            retention: .evidence
        )
        if currentLaunchRequest == nil || currentLaunchRequest != request {
            observationGeneration &+= 1
        }
        currentLaunchRequest = request
        subtitleSelectionIntent = SubtitleSelectionIntent(preference: request.initialTrackSelection?.subtitleTrack)
        enterPlayingResidency()
        updateLoadingState { stateMachine in
            stateMachine.beginOpening(
                runtimeGeneration: observationGeneration,
                requestID: String(describing: request.id)
            )
        }
        prefetchedMetadata = request.initialMetadata
        diagnostics = PlaybackDiagnostics()
        resetSlowDiagnosticsState()
        playbackPosition = .init(seconds: 0, duration: 0)
        currentPlaybackSpeed = .default
        presentationState = .placeholder
        let retainedActiveFailure = userVisibleIssue?.activePlaybackFailure.flatMap {
            $0.requestID == request.id ? userVisibleIssue : nil
        }
        setUserVisibleIssue(retainedActiveFailure)
        lastResolvedProfile = nil
        startsWhenAttached = true
        actualPlaybackSeconds = 0
        didEndNaturally = false
        actualPlaybackAccumulator.reset()
        selectedProjectionType = .flat
        selectedHorizontalFieldOfViewDegrees = nil
        selectedStereoLayout = .mono
        usesDolbyVisionFallback = false
        sourceVideoContentKind = .rectilinear
        sourceStereoLayout = .mono
        sourceMediaFormatIsCaptured = false
        usesSourceFormat = true
        mediaFormatIsKnown = false
        mediaKind = .video
        audioSpectrumFrame = .silent
        videoRendererIsPublished = false
        videoComponentRevision = 0
        boundVideoComponentRevision = nil
        rendererPixelVideoComponentRevision = nil
        rendererPixelStreamEpoch = nil
        effectiveVideoFormatRevision = nil
        technicalSessionFormatReplacementIsPending = false
        technicalSessionMediaFormatInterpretation = nil
        activeTechnicalSessionID = nil
        firstAttachedPresentationForActiveTechnicalSession = nil
        rendererTransferCoordinator.resetBindingHistoryForPlaybackPreparation()
        publishRendererTransferObservation()
        invalidatePendingDisplayedImageClear()
        resetFrameStepping()
    }

    public func beginExternalVideoLoading(sessionID: String) {
        guard currentLaunchRequest == nil,
              externalVideoSessionID != sessionID else { return }
        if externalVideoSessionID != nil {
            teardownExternalVideoSession()
        }
        generation += 1
        discardSurfaceTransportIntent()
        resetPresentationForExternalSession()
        externalVideoSessionID = sessionID
        lifecycle = .loading
        enterPlayingResidency()
        updateLoadingState { stateMachine in
            stateMachine.beginOpening(
                runtimeGeneration: observationGeneration,
                requestID: sessionID
            )
        }
    }

    public func finishExternalVideoLoading(sessionID: String) {
        guard externalVideoSessionID == sessionID else { return }
        updateLoadingState { stateMachine in
            stateMachine.bindTechnicalSession(
                sessionID,
                runtimeGeneration: observationGeneration
            )
            stateMachine.presentationBecameUsable(
                technicalSessionID: sessionID,
                runtimeGeneration: observationGeneration
            )
        }
    }

    /// Presents a session whose samples are produced outside PlaybackCore in the
    /// player window. The runtime owns the renderer, the presentation and the
    /// window's residency while the session is attached; the session's own owner
    /// keeps decoding, pacing and its lifecycle.
    public func beginExternalVideoSession(
        sessionID: String,
        renderer: PlaybackExternalVideoRenderer
    ) throws {
        guard currentLaunchRequest == nil else {
            throw RuntimeError.playerWindowBusy
        }
        if externalVideoSessionID == sessionID,
           rendererTransferCoordinator.activeRenderer === renderer.renderer {
            return
        }
        if externalVideoSessionID != nil, externalVideoSessionID != sessionID {
            teardownExternalVideoSession()
        }
        generation += 1
        resetPresentationForExternalSession()
        do {
            try rendererTransferCoordinator.installActive(
                .init(externallyDrivenSessionID: sessionID, renderer: renderer.renderer)
            )
        } catch let error as RendererTransferCoordinator.TransferError {
            throw runtimeError(for: error)
        }
        externalVideoSessionID = sessionID
        mediaKind = .video
        updateActiveSessionID(sessionID)
        activeTechnicalSessionID = sessionID
        videoRendererIsPublished = true
        videoComponentRevision &+= 1
        startsWhenAttached = false
        lifecycle = .playing
        publishRendererTransferObservation()
        enterPlayingResidency()
        if externalLoadingIsOpening(for: sessionID) {
            updateLoadingState { stateMachine in
                stateMachine.bindTechnicalSession(
                    sessionID,
                    runtimeGeneration: observationGeneration
                )
            }
        } else {
            updateLoadingState { $0.clear() }
        }
        SurfaceInputProbes.record(
            "externalSession.begin session=\(sessionID)",
            retention: .evidence
        )
    }

    private func externalLoadingIsOpening(for sessionID: String) -> Bool {
        guard case .loading(.opening(let evidence)) = loadingState else {
            return false
        }
        return evidence.requestID == sessionID
    }

    /// Ends the externally driven session and returns the player window to
    /// browsing. The session's owner hears about it through
    /// `externalVideoSessionDidEnd` and stops its own media session.
    public func endExternalVideoSession() {
        guard let sessionID = externalVideoSessionID else { return }
        teardownExternalVideoSession()
        residency = .browsing
        SurfaceInputProbes.record(
            "externalSession.end session=\(sessionID)",
            retention: .evidence
        )
        externalVideoSessionDidEnd?()
    }

    /// Releases what the runtime holds for an externally driven session without
    /// ending the session on its owner's side: the owner is ending it, or a
    /// different session is taking its place.
    private func teardownExternalVideoSession() {
        generation += 1
        externalVideoSessionID = nil
        externalVideoInformation = nil
        detach()
        rendererTransferCoordinator.releaseExternallyDrivenActive()
        clearPresentation()
        updateLoadingState { $0.clear() }
    }

    private func resetPresentationForExternalSession() {
        deferredNaturalEndSessionID = nil
        sharedSurfaceGestureController?.cancel()
        seekIntentGeneration &+= 1
        seekIsInProgress = false
        presentationState = .placeholder
        diagnostics = PlaybackDiagnostics()
        resetSlowDiagnosticsState()
        playbackPosition = .init(seconds: 0, duration: 0)
        currentPlaybackSpeed = .default
        startsWhenAttached = false
        selectedProjectionType = .flat
        selectedHorizontalFieldOfViewDegrees = nil
        selectedStereoLayout = .mono
        usesDolbyVisionFallback = false
        sourceVideoContentKind = .rectilinear
        sourceStereoLayout = .mono
        sourceMediaFormatIsCaptured = false
        usesSourceFormat = true
        mediaFormatIsKnown = true
        mediaKind = .video
        audioSpectrumFrame = .silent
        videoRendererIsPublished = false
        boundVideoComponentRevision = nil
        rendererPixelVideoComponentRevision = nil
        rendererPixelStreamEpoch = nil
        effectiveVideoFormatRevision = nil
        technicalSessionFormatReplacementIsPending = false
        technicalSessionMediaFormatInterpretation = nil
        activeTechnicalSessionID = nil
        firstAttachedPresentationForActiveTechnicalSession = nil
        rendererTransferCoordinator.resetBindingHistoryForPlaybackPreparation()
        publishRendererTransferObservation()
        invalidatePendingDisplayedImageClear()
        resetFrameStepping()
    }

    public func applyPrefetchedMetadata(_ metadata: PlaybackMediaMetadata) {
        prefetchedMetadata = prefetchedMetadata?.merging(with: metadata) ?? metadata
        refreshResolvedLightSpillGamma()
    }

    public func setSessionLifecycleHandler(
        _ handler: ((SessionLifecycleEvent) -> Void)?
    ) {
        sessionLifecycleHandler = handler
    }

    #if DEBUG
        public func debugSetSeekGate(_ gate: (@MainActor () async -> Void)?) {
            seekGate = gate
        }

        public func debugSetPlaybackSwitchSampleHandler(
            _ handler: (@Sendable (
                PlaybackSwitchRendererSample,
                MediaByteStreamDebugCounters?
            ) -> Void)?
        ) {
            playbackSwitchSampleHandler = handler
            rendererTransferCoordinator.applyToActiveAndPreparedDrivers { driver in
                installPlaybackSwitchSampleHandler(
                    on: driver,
                    byteStreamHandle: currentLaunchRequest?.source.byteStreamHandle
                )
            }
        }

        public func debugSetPlaybackFormatSwitchHandler(_ handler: (() -> Void)?) {
            playbackFormatSwitchHandler = handler
        }

        public func debugCurrentByteStreamCounters() -> MediaByteStreamDebugCounters? {
            currentLaunchRequest?.source.byteStreamHandle?.debugCounters()
        }

        public func debugCapturePlaybackSwitchRendererState() {
            rendererTransferCoordinator.capturePlaybackSwitchRendererState()
        }

        public func debugArmPresentationSettlementFault(
            _ fault: DebugPresentationSettlementFault
        ) {
            debugPendingPresentationSettlementFault = fault
        }

        public func debugClearPresentationSettlementFault() {
            debugPendingPresentationSettlementFault = nil
        }

        private func debugConsumePresentationSettlementFault()
            -> DebugPresentationSettlementFault? {
            defer { debugPendingPresentationSettlementFault = nil }
            return debugPendingPresentationSettlementFault
        }

        private func installPlaybackSwitchSampleHandler(
            on driver: PlaybackMediaSessionDriver?,
            byteStreamHandle: MediaByteStreamHandle?
        ) {
            guard let driver else { return }
            guard let playbackSwitchSampleHandler else {
                driver.setPlaybackSwitchRendererSampleSink(nil)
                return
            }
            driver.setPlaybackSwitchRendererSampleSink(
                PlaybackSwitchRendererSampleForwarder(
                    byteStreamHandle: byteStreamHandle,
                    handler: playbackSwitchSampleHandler
                )
            )
            driver.capturePlaybackSwitchRendererState()
        }
    #endif

    public func preparePaused(
        _ request: PlaybackLaunchRequest,
        startTimeSeconds: Double,
        initialFormat: MediaFormat? = nil
    ) async throws {
        try await openSession(
            request,
            startTimeSeconds: startTimeSeconds,
            initialSpeed: .default,
            initialFormat: initialFormat,
            startsPaused: true
        )
    }

    public func open(
        _ request: PlaybackLaunchRequest,
        startTimeSeconds: Double = 0,
        initialSpeed: PlaybackModel.PlaybackSpeed = .default,
        initialFormat: MediaFormat? = nil
    ) async throws {
        try await openSession(
            request,
            startTimeSeconds: startTimeSeconds,
            initialSpeed: initialSpeed,
            initialFormat: initialFormat,
            startsPaused: false
        )
    }

    private func openSession(
        _ request: PlaybackLaunchRequest,
        startTimeSeconds: Double,
        initialSpeed: PlaybackModel.PlaybackSpeed,
        initialFormat: MediaFormat?,
        startsPaused: Bool
    ) async throws {
        let interval = signposter.beginInterval("OpenPlayback")
        defer { signposter.endInterval("OpenPlayback", interval) }
        generation += 1
        let openGeneration = generation
        let startTimeSeconds = max(0, startTimeSeconds)
        prepareForPlayback(request)
        currentPlaybackSpeed = initialSpeed
        if let initialFormat {
            publishFormat(
                projection: MediaFormatInterpreter.playbackProjection(
                    from: initialFormat.projection
                ),
                horizontalFieldOfViewDegrees: initialFormat.horizontalFieldOfViewDegrees,
                stereo: MediaFormatInterpreter.playbackStereoLayout(
                    from: initialFormat.stereoLayout
                ),
                usesDolbyVisionFallback: initialFormat.usesDolbyVisionFallback
            )
        }
        logger.info("open requested source=\(request.displayName, privacy: .public)")

        do {
            PlaybackTrace.event("runtime.open.awaitClose pending=\(closingTask != nil)")
            let awaitedClose = closingTask
            await awaitedClose?.value
            if closingTask == awaitedClose {
                closingTask = nil
            }
            PlaybackTrace.event("runtime.open.closeSettled")
            guard generation == openGeneration, !Task.isCancelled else { return }
            guard request.sourceAccess?.ensureActive() != false else {
                throw RuntimeError.sourceAccessUnavailable
            }
            request.source.byteStreamHandle?.useContainerIndex(
                for: request.versionedIdentity?.contentRevision
            )
            let driver = rendererTransferCoordinator.driverForOpen(
                openingDriver: &openingTechnicalSessionDriver,
                bindIfCreated: { [self] in
                    bindDriverCallbacks(to: $0)
                }
            )
            let openResult: PlaybackMediaSessionDriver.OpenResult
            do {
                openResult = try await driver.open(
                    .init(
                        url: request.url,
                        contentSelection: request.contentSelection,
                        discStreamLanguages: request.discStreamLanguages,
                        startTime: CMTime(
                            seconds: startTimeSeconds,
                            preferredTimescale: 60_000
                        ),
                        startsPaused: startsPaused,
                        initialRate: Float(initialSpeed.value),
                        initialAudioSelection: request.initialAudioSelection,
                        sourceTransport: request.source.playbackCoreTransport,
                        stereoOverride: initialFormat.map {
                            MediaFormatInterpreter.playbackStereoLayout(
                                from: $0.stereoLayout
                            )
                        },
                        projectionOverride: initialFormat.map {
                            MediaFormatInterpreter.playbackProjection(
                                from: $0.projection
                            )
                        },
                        horizontalFieldOfViewDegrees:
                            initialFormat?.horizontalFieldOfViewDegrees,
                        usesDolbyVisionFallback:
                            initialFormat?.usesDolbyVisionFallback == true,
                        provenance: "Enchron",
                        accessRequirement: request.source.isRemote
                            ? "networkSource"
                            : "securityScopedFile"
                    )
                )
                request.source.byteStreamHandle?.finishContainerIndex()
            } catch {
                request.source.byteStreamHandle?.discardContainerIndex()
                throw error
            }
            PlaybackTrace.event("runtime.open.driverOpened")
            let sourceSnapshot = openResult.debugSnapshot
            let sessionResource = openResult.resource
            #if DEBUG
                installPlaybackSwitchSampleHandler(
                    on: driver,
                    byteStreamHandle: request.source.byteStreamHandle
                )
            #endif
            let sourceFormat = MediaFormatInterpreter.sourceFormat(
                from: sourceSnapshot.mediaFormatSignaling
            )
            guard generation == openGeneration else {
                await driver.close()
                if openingTechnicalSessionDriver === driver {
                    openingTechnicalSessionDriver = nil
                }
                releaseSourceAccessIfUnowned(request.sourceAccess)
                return
            }
            try rendererTransferCoordinator.installActive(sessionResource)
            PlaybackTrace.event("runtime.open.rendererInstalled")
            activeSourceReadFailureSequence = request.source.byteStreamHandle?
                .latestReadFailure()?.sequence ?? 0
            if openingTechnicalSessionDriver === driver {
                openingTechnicalSessionDriver = nil
            }
            mediaKind = openResult.mediaKind
            updateActiveSessionID(sessionResource.sessionID)
            activeTechnicalSessionID = sessionResource.sessionID
            updateLoadingState { stateMachine in
                stateMachine.bindTechnicalSession(
                    sessionResource.sessionID,
                    runtimeGeneration: observationGeneration
                )
            }
            publishSourceMediaFormat(
                sourceFormat,
                isCaptured: sourceSnapshot.providerOpen != nil
                    || sourceSnapshot.lastVideoSample != nil
            )
            publishEffectiveFormatAfterSourceDiscovery(initialFormat)
            technicalSessionMediaFormatInterpretation = effectiveMediaFormatInterpretation
            let selectedAudioStreamIndex = openResult.selectedAudioStreamIndex
            availableAudioTracks = driver.availableAudioTracks.map {
                Self.audioTrack(
                    $0,
                    isDefault: $0.streamIndex == selectedAudioStreamIndex
                )
            }
            currentAudioTrackID = selectedAudioStreamIndex.map(String.init)
            availableSubtitleTracks = driver.availableSubtitleTracks.map(Self.subtitleTrack)
            currentSubtitleTrackID = driver.selectedSubtitleTrackID
            activeSubtitleCues = driver.activeSubtitleCues
            activeSubtitleFrame = driver.activeSubtitleFrame
            PlaybackTrace.event(
                "runtime.open.audioActivate.begin tracks=\(availableAudioTracks.count)"
            )
            try await audioSessionLifecycle.activateIfNeeded(
                hasAudio: !availableAudioTracks.isEmpty
            )
            PlaybackTrace.event("runtime.open.audioActivate.end")
            guard generation == openGeneration,
                  activeSessionID == sessionResource.sessionID,
                  rendererTransferCoordinator.isActive(driver) else {
                await driver.close()
                if activeSessionID == nil {
                    await audioSessionLifecycle.deactivate()
                }
                releaseSourceAccessIfUnowned(request.sourceAccess)
                return
            }
            recordAudioSessionFact()
            videoRendererIsPublished = mediaKind == .video
            publishRendererTransferObservation()
            SurfaceInputProbes.record(
                "rendererOwnership.open stage=rendererPublished"
                    + " technical=\(sessionResource.sessionID)"
                    + " holder=\(rendererConsumerPresentation?.rawValue ?? "none")"
                    + "/\(Self.probeEntity(rendererConsumerEntityID))",
                retention: .evidence
            )
            startAutomaticExternalSubtitles(on: driver, logicalSessionID: sessionResource.sessionID)
            logger.info("session prepared id=\(sessionResource.sessionID, privacy: .public)")
            if mediaKind == .audioOnly {
                try rendererTransferCoordinator.audioOnlyPresentationDidBecomeReady()
                try rendererTransferCoordinator.start()
                startsWhenAttached = false
                presentationState = .audioVisible
                markActivePresentationUsable()
            }
        } catch {
            guard generation == openGeneration else {
                releaseSourceAccessIfUnowned(request.sourceAccess)
                return
            }
            let issue: PlaybackUserVisibleIssue
            if let activeFailure = userVisibleIssue?.activePlaybackFailure,
               activeFailure.requestID == request.id {
                issue = .activePlaybackFailure(activeFailure)
            } else if let runtimeError = error as? RuntimeError,
               case .sourceAccessUnavailable = runtimeError {
                issue = .sourceAccessUnavailable
            } else if let controlError = error as? PlaybackControlError,
                      case .unsupportedVideoCodec(let codecName) = controlError {
                issue = .unsupportedVideoCodec(
                    PlaybackUnsupportedVideoCodec(codecName: codecName)
                )
            } else {
                issue = .mediaOpeningFailed
            }
            fail(error, issue: issue)
            throw error
        }
    }

    private func enterPlayingResidency() {
        if case .playing = residency { return }
        residency = .playing(host: playbackHost)
    }

    public func attach(
        entityID: String,
        realityViewID: String,
        presentation: PlaybackPresentation
    ) throws {
        guard activeSessionID != nil,
              rendererTransferCoordinator.hasActiveResource else {
            throw RuntimeError.noSession
        }
        if attachment?.entityID == entityID,
           attachment?.realityViewID == realityViewID,
           attachment?.presentation == presentation { return }
        detach()
        let shouldStart = startsWhenAttached
        rendererTransferCoordinator.recordRealityKitBinding(
            entityIdentity: entityID,
            active: true
        )
        rendererTransferCoordinator.recordPresentationBinding(
            realityViewIdentity: realityViewID,
            platform: platformName,
            attached: true,
            sceneContainer: presentation.sceneContainer,
            sceneLifecycle: "activeRealityView"
        )
        try rendererTransferCoordinator.presentationDidAttach()
        do {
            if shouldStart {
                try rendererTransferCoordinator.start()
                startsWhenAttached = false
            }
        } catch {
            let failedSessionID = activeSessionID
            Task { @MainActor [weak self] in
                guard let self,
                      activeSessionID == failedSessionID else { return }
                await audioSessionLifecycle.deactivate()
                recordAudioSessionFact()
            }
            rendererTransferCoordinator.recordPresentationBinding(
                realityViewIdentity: realityViewID,
                platform: platformName,
                attached: false,
                sceneContainer: presentation.sceneContainer,
                sceneLifecycle: "attachFailed"
            )
            rendererTransferCoordinator.recordRealityKitBinding(
                entityIdentity: entityID,
                active: false
            )
            throw error
        }
        attachment = Attachment(entityID: entityID, realityViewID: realityViewID, presentation: presentation)
        attachedPresentation = presentation
        if firstAttachedPresentationForActiveTechnicalSession == nil {
            firstAttachedPresentationForActiveTechnicalSession = presentation
        }
        presentationState = .placeholder
        logger.info("surface attached presentation=\(String(describing: presentation), privacy: .public) entity=\(entityID, privacy: .public)")
    }

    public func detach() {
        guard activeSessionID != nil,
              rendererTransferCoordinator.hasActiveResource,
              let attachment else { return }
        rendererTransferCoordinator.recordPresentationBinding(
            realityViewIdentity: attachment.realityViewID,
            platform: platformName,
            attached: false,
            sceneContainer: attachment.presentation.sceneContainer,
            sceneLifecycle: "detachedRealityView"
        )
        rendererTransferCoordinator.recordRealityKitBinding(
            entityIdentity: attachment.entityID,
            active: false
        )
        logger.info("surface detached presentation=\(String(describing: attachment.presentation), privacy: .public)")
        self.attachment = nil
        attachedPresentation = nil
    }

    public func detachSurface(entityID: String, realityViewID: String) {
        guard attachment?.entityID == entityID,
              attachment?.realityViewID == realityViewID else {
            logger.notice("stale surface detach ignored entity=\(entityID, privacy: .public)")
            return
        }
        detach()
    }

    public func claimRendererConsumer(
        presentation: PlaybackPresentation,
        entityID: String
    ) throws {
        let previous = rendererTransferCoordinator.consumerSnapshot
        let result = rendererTransferCoordinator.claimConsumer(
            presentation: presentation,
            entityID: entityID
        )
        let current = rendererTransferCoordinator.consumerSnapshot
        let discarded: RendererTransferCoordinator.DiscardedConsumer?
        if case .granted(let spentConsumer) = result {
            discarded = spentConsumer
        } else {
            discarded = nil
        }
        if let discarded {
            SurfaceInputProbes.record(
                "rendererOwnership.discardSpent"
                    + " holder=\(discarded.presentation.rawValue)"
                    + "/\(Self.probeEntity(discarded.entityID))"
                    + " recordEpoch=\(discarded.recordEpoch)"
                    + " currentEpoch=\(discarded.currentEpoch)",
                retention: .evidence
            )
            clearVideoComponentBindingObservation()
        }
        let facts = discarded == nil
            ? previous
            : RendererTransferCoordinator.ConsumerSnapshot(
                presentation: nil,
                entityID: nil,
                releasedPresentation: nil,
                releasedEntityID: nil,
                rendererEpoch: current.rendererEpoch,
                consumerEpoch: nil,
                lastBoundEntityID: nil,
                boundVideoComponentRevision: nil
            )
        let releasedFacts: String
        if let releasedPresentation = facts.releasedPresentation,
           let releasedEntityID = facts.releasedEntityID {
            releasedFacts = "\(releasedPresentation.rawValue)"
                + "/\(Self.probeEntity(releasedEntityID))"
        } else {
            releasedFacts = "none"
        }
        let ownershipFacts = "target=\(presentation.rawValue)/\(Self.probeEntity(entityID))"
            + " holder=\(facts.presentation?.rawValue ?? "none")"
            + "/\(Self.probeEntity(facts.entityID))"
            + " released=\(releasedFacts)"
        publishRendererTransferObservation()
        switch result {
        case .unchanged:
            return
        case .granted:
            SurfaceInputProbes.record(
                "rendererOwnership.claim outcome=granted \(ownershipFacts)",
                retention: .evidence
            )
        case .busy(let currentPresentation):
            SurfaceInputProbes.record(
                "rendererOwnership.claim outcome=busy \(ownershipFacts)",
                retention: .evidence
            )
            throw RuntimeError.rendererConsumerBusy(currentPresentation)
        case .transferPending:
            SurfaceInputProbes.record(
                "rendererOwnership.claim outcome=transferPending \(ownershipFacts)",
                retention: .evidence
            )
            throw RuntimeError.rendererTransferPending
        }
    }

    static func probeEntity(_ entityID: String?) -> String {
        guard let entityID else { return "none" }
        return String(entityID.suffix(10))
    }

    public func releaseRendererConsumer(
        presentation: PlaybackPresentation,
        entityID: String,
        preservingVideoComponent: Bool = false
    ) {
        let previous = rendererTransferCoordinator.consumerSnapshot
        guard rendererTransferCoordinator.releaseConsumer(
            presentation: presentation,
            entityID: entityID,
            preservingVideoComponent: preservingVideoComponent
        ) else {
            SurfaceInputProbes.record(
                "rendererOwnership.release outcome=guardRejected"
                    + " requested=\(presentation.rawValue)/\(Self.probeEntity(entityID))"
                    + " holder=\(previous.presentation?.rawValue ?? "none")"
                    + "/\(Self.probeEntity(previous.entityID))",
                retention: .evidence
            )
            return
        }
        SurfaceInputProbes.record(
            "rendererOwnership.release outcome=released"
                + " holder=\(presentation.rawValue)/\(Self.probeEntity(entityID))",
            retention: .evidence
        )
        if preservingVideoComponent == false {
            clearVideoComponentBindingObservation(for: entityID)
        }
        publishRendererTransferObservation()
        logger.notice(
            "renderer consumer released presentation=\(String(describing: presentation), privacy: .public) entity=\(entityID, privacy: .public)"
        )
    }

    func waitUntilRendererConsumerIsReleased(
        from sourcePresentation: PlaybackPresentation? = nil,
        timeout: Duration = .seconds(2)
    ) async -> Bool {
        if rendererTransferCoordinator.consumerIsReleased(from: sourcePresentation) {
            return true
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
            if rendererTransferCoordinator.consumerIsReleased(from: sourcePresentation) {
                return true
            }
        }
        logger.error(
            "renderer consumer release timed out presentation=\(String(describing: self.rendererConsumerPresentation), privacy: .public)"
        )
        return false
    }

    public func pause() {
        updateLoadingState { $0.clearTransientLoading() }
        resumeHealingArmed = false
        PlaybackTrace.event("runtime.pause.request lifecycle=\(lifecycle.label)")
        guard let activeSessionID else {
            fail(RuntimeError.noSession)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await performSpatialPlaybackTransport(
                    .pause(mediaSessionID: activeSessionID)
                )
            } catch {
                fail(error)
            }
        }
    }

    /// Off the play path: refresh a renderer the system flushed while the app
    /// was away, so a later tap on play does not pay for it. Silent by design —
    /// the play path still owns telling the user that something failed.
    public func prepareRendererForResume() {
        guard productLifecycle == .paused else { return }
        Task { @MainActor [weak self] in
            await self?.rendererTransferCoordinator.prepareVideoRendererForResume()
        }
    }

    public func resume() {
        if productLifecycle == .failed, onResumeHealingRequired?() == true { return }
        PlaybackTrace.event("runtime.resume.request lifecycle=\(lifecycle.label)")
        SurfaceInputProbes.record(
            "resumeCalled lifecycle=\(lifecycle.label) armed=\(resumeHealingArmed)",
            retention: .evidence
        )
        guard let activeSessionID else {
            fail(RuntimeError.noSession)
            return
        }
        guard resumeTask == nil else {
            SurfaceInputProbes.record(
                "resumeDeduped lifecycle=\(lifecycle.label)",
                retention: .evidence
            )
            return
        }
        resumeHealingArmed = true
        let resumeGeneration = generation
        resumeTask = Task { @MainActor [weak self] in
            defer { self?.resumeTask = nil }
            guard let self else { return }
            await self.onAwaitSourceReady?()
            guard generation == resumeGeneration else { return }
            do {
                try await performSpatialPlaybackTransport(
                    .resume(mediaSessionID: activeSessionID)
                )
                resumeHealingArmed = false
            } catch {
                guard generation == resumeGeneration else { return }
                if resumeHealingArmed, !controlRejectionIsBenign(error),
                   onResumeHealingRequired?() == true {
                    resumeHealingArmed = false
                    return
                }
                fail(error)
            }
        }
    }

    private func consumeResumeHealing() -> Bool {
        guard resumeHealingArmed else { return false }
        resumeHealingArmed = false
        SurfaceInputProbes.record(
            "resumeHealingBegan kind=driverFailure",
            retention: .evidence
        )
        return onResumeHealingRequired?() ?? false
    }

    public func performSpatialPlaybackTransport(
        _ intent: SpatialPlaybackTransportIntent
    ) async throws {
        let holdsExternallyDrivenSession = externalVideoSessionID != nil
        guard activeSessionID == intent.mediaSessionID,
              rendererTransferCoordinator.hasActiveDriver
                  || holdsExternallyDrivenSession else {
            throw RuntimeError.mediaSessionChanged
        }

        switch intent {
        case .pause:
            updateLoadingState { $0.clearTransientLoading() }
            if holdsExternallyDrivenSession { return }
            if productLifecycle == .paused { return }
            guard productLifecycle == .playing else {
                throw RuntimeError.spatialPlaybackTransportUnavailable(productLifecycle)
            }
            PlaybackTrace.event("runtime.pause.request lifecycle=\(lifecycle.label)")
            try rendererTransferCoordinator.pause()
            PlaybackTrace.event("runtime.pause.completed")
        case .resume:
            if productLifecycle == .playing { return }
            guard productLifecycle == .paused || productLifecycle == .ready else {
                throw RuntimeError.spatialPlaybackTransportUnavailable(productLifecycle)
            }
            PlaybackTrace.event("runtime.resume.request lifecycle=\(lifecycle.label)")
            try await audioSessionLifecycle.activateIfNeeded(
                hasAudio: !availableAudioTracks.isEmpty
            )
            guard activeSessionID == intent.mediaSessionID,
                  rendererTransferCoordinator.hasActiveDriver else {
                throw RuntimeError.mediaSessionChanged
            }
            recordAudioSessionFact()
            if mediaKind == .audioOnly {
                try rendererTransferCoordinator.play()
                PlaybackTrace.event("runtime.resume.completed kind=audioOnly")
                return
            }
            var continuity = try await rendererTransferCoordinator
                .playAndVerifyRendererGraphContinuity()
            if continuity.explicitPlayMayContinue == false {
                beginRecoveryIndication()
                SurfaceInputProbes.record(
                    "playbackRecovery began condition=\(continuity.rawValue)",
                    retention: .evidence
                )
                defer { endRecoveryIndication() }
                continuity = try await rendererTransferCoordinator
                    .playAndVerifyRendererGraphContinuity(
                        timeout: Self.recoveryVerificationTimeout
                    )
                SurfaceInputProbes.record(
                    "playbackRecovery resolved condition=\(continuity.rawValue)",
                    retention: .evidence
                )
            }
            guard continuity.explicitPlayMayContinue else {
                try? rendererTransferCoordinator.pause()
                throw RuntimeError.rendererGraphPlaybackDidNotAdvance(continuity)
            }
            if continuity == .awaitingDisplayedFrameAdvance {
                logger.notice(
                    "explicit Play kept running while displayed-frame identity awaits visual evidence"
                )
            }
            if continuity == .supersededByPause {
                PlaybackTrace.event("runtime.resume.supersededByPause")
                return
            }
            PlaybackTrace.event("runtime.resume.completed")
        }

        guard activeSessionID == intent.mediaSessionID else {
            throw RuntimeError.mediaSessionChanged
        }
    }

    public func beginPlaybackForPresentationSettlement(
        mediaSessionID: String
    ) async throws {
        guard mediaKind == .video else {
            throw RuntimeError.audioOnlyRequiresWindowPresentation
        }
        let holdsExternallyDrivenSession = externalVideoSessionID != nil
        guard activeSessionID == mediaSessionID,
              holdsExternallyDrivenSession
                || rendererTransferCoordinator.hasActiveDriver else {
            throw RuntimeError.mediaSessionChanged
        }
        if holdsExternallyDrivenSession || productLifecycle == .playing { return }
        guard productLifecycle == .paused || productLifecycle == .ready else {
            throw RuntimeError.spatialPlaybackTransportUnavailable(productLifecycle)
        }
        try await audioSessionLifecycle.activateIfNeeded(
            hasAudio: !availableAudioTracks.isEmpty
        )
        guard activeSessionID == mediaSessionID,
              rendererTransferCoordinator.hasActiveDriver else {
            throw RuntimeError.mediaSessionChanged
        }
        recordAudioSessionFact()
        try await rendererTransferCoordinator.waitUntilTimelineReadyForControl()
        guard activeSessionID == mediaSessionID,
              rendererTransferCoordinator.hasActiveDriver else {
            throw RuntimeError.mediaSessionChanged
        }
        try rendererTransferCoordinator.playWithExternallyManagedFirstVideoFrameDeadline()
    }

    private static let seekLogger = Logger(
        subsystem: "app.enchron",
        category: "Playback"
    )

    public func seek(
        to seconds: Double,
        event: PlaybackSeekEvent = .progressBar
    ) {
        updateLoadingState { $0.clearTransientLoading() }
        resetActualPlaybackSampling()
        invalidatePendingDisplayedImageClear()
        let nonnegativeTarget = max(0, seconds)
        let target = playbackPosition.duration > 0
            ? min(playbackPosition.duration, nonnegativeTarget)
            : nonnegativeTarget
        let targetBoundary: PlaybackSeekTargetBoundary = playbackPosition.duration > 0
            && target >= playbackPosition.duration
            ? .end
            : .beforeEnd
        let intent = PlaybackSeekPolicy.intent(
            for: event,
            lifecycle: productLifecycle,
            targetBoundary: targetBoundary
        )
        beginEndedRecoveryIfNeeded(targetBoundary: targetBoundary)
        seekIntentGeneration &+= 1
        let seekGeneration = seekIntentGeneration
        let playbackObservationGeneration = observationGeneration
        seekIsInProgress = true
        let seekStartedAt = Date()
        PlaybackRuntime.seekLogger.info(
            "playback.seek.start target=\(target, privacy: .public)"
        )
        beginSeekIndication(targetSeconds: target, seekGeneration: seekGeneration)
        holdPosition(at: target)
        Task { [weak self] in
            guard let self else { return }
            defer {
                if self.seekIntentGeneration == seekGeneration {
                    PlaybackRuntime.seekLogger.info(
                        "playback.seek.ready ms=\(Int(Date().timeIntervalSince(seekStartedAt) * 1000), privacy: .public)"
                    )
                    self.seekIsInProgress = false
                    self.endSeekIndication(seekGeneration: seekGeneration)
                    self.releasePositionHoldIfIdle()
                    self.settleDeferredNaturalEnd()
                }
            }
            #if DEBUG
                await seekGate?()
            #endif
            do {
                guard seekIntentGeneration == seekGeneration,
                      observationGeneration == playbackObservationGeneration else { return }
                guard rendererTransferCoordinator.hasActiveDriver else {
                    throw RuntimeError.noSession
                }
                try await rendererTransferCoordinator.seek(
                    to: CMTime(seconds: target, preferredTimescale: 600),
                    after: intent
                )
                guard seekIntentGeneration == seekGeneration,
                      observationGeneration == playbackObservationGeneration else { return }
                emitPlaybackObservation(
                    .seekCompleted(positionSeconds: target),
                    generation: playbackObservationGeneration
                )
            } catch let error as PlaybackControlError {
                guard seekIntentGeneration == seekGeneration,
                      observationGeneration == playbackObservationGeneration else { return }
                if case .seekSuperseded = error { return }
                fail(error)
            } catch {
                guard seekIntentGeneration == seekGeneration,
                      observationGeneration == playbackObservationGeneration else { return }
                fail(error)
            }
        }
    }

    public func skip(by delta: Double) {
        updateLoadingState { $0.clearTransientLoading() }
        resetActualPlaybackSampling()
        invalidatePendingDisplayedImageClear()
        let intent = PlaybackSeekPolicy.intent(
            for: .skip,
            lifecycle: productLifecycle,
            targetBoundary: .beforeEnd
        )
        let target = max(
            0,
            playbackPosition.duration > 0
                ? min(playbackPosition.duration, playbackPosition.seconds + delta)
                : playbackPosition.seconds + delta
        )
        beginEndedRecoveryIfNeeded(
            targetBoundary: playbackPosition.duration > 0
                && target >= playbackPosition.duration
                ? .end
                : .beforeEnd
        )
        seekIntentGeneration &+= 1
        let seekGeneration = seekIntentGeneration
        let playbackObservationGeneration = observationGeneration
        seekIsInProgress = true
        let seekStartedAt = Date()
        PlaybackRuntime.seekLogger.info(
            "playback.seek.start target=\(target, privacy: .public)"
        )
        beginSeekIndication(targetSeconds: target, seekGeneration: seekGeneration)
        holdPosition(at: target)
        Task { [weak self] in
            guard let self else { return }
            defer {
                if self.seekIntentGeneration == seekGeneration {
                    PlaybackRuntime.seekLogger.info(
                        "playback.seek.ready ms=\(Int(Date().timeIntervalSince(seekStartedAt) * 1000), privacy: .public)"
                    )
                    self.seekIsInProgress = false
                    self.endSeekIndication(seekGeneration: seekGeneration)
                    self.releasePositionHoldIfIdle()
                    self.settleDeferredNaturalEnd()
                }
            }
            #if DEBUG
                await seekGate?()
            #endif
            do {
                guard seekIntentGeneration == seekGeneration,
                      observationGeneration == playbackObservationGeneration else { return }
                guard rendererTransferCoordinator.hasActiveDriver else {
                    throw RuntimeError.noSession
                }
                try await rendererTransferCoordinator.seek(
                    by: CMTime(seconds: delta, preferredTimescale: 600),
                    after: intent
                )
                guard seekIntentGeneration == seekGeneration,
                      observationGeneration == playbackObservationGeneration else { return }
                emitPlaybackObservation(
                    .seekCompleted(positionSeconds: target),
                    generation: playbackObservationGeneration
                )
            } catch let error as PlaybackControlError {
                guard seekIntentGeneration == seekGeneration,
                      observationGeneration == playbackObservationGeneration else { return }
                if case .seekSuperseded = error { return }
                fail(error)
            } catch {
                guard seekIntentGeneration == seekGeneration,
                      observationGeneration == playbackObservationGeneration else { return }
                fail(error)
            }
        }
    }

    public func surfaceGestureController(session: PlaybackSessionModel) -> PlaybackSurfaceGestureController {
        if let controller = sharedSurfaceGestureController, controller.session === session {
            return controller
        }
        sharedSurfaceGestureController?.cancel()
        let controller = PlaybackSurfaceGestureController(runtime: self, session: session)
        sharedSurfaceGestureController = controller
        return controller
    }

    var surfaceTransportIsSettled: Bool {
        productLifecycle == .playing || productLifecycle == .paused
    }

    func togglePlaybackFromSurfaceGesture() {
        guard let desired = surfaceTransportIntent.toggle(
            isPlaying: productLifecycle == .playing,
            settled: surfaceTransportIsSettled
        ) else {
            SurfaceInputProbes.record(
                "gesture.transport.rejected reason=unsettled lifecycle=\(productLifecycle.rawValue)",
                retention: .evidence
            )
            return
        }
        SurfaceInputProbes.record(
            "gesture.transport.toggle desired=\(desired) lifecycle=\(productLifecycle.rawValue)",
            retention: .evidence
        )
        applySurfaceTransportIntentWhenReady()
    }

    /// Drops whatever transport a surface gesture queued, so it cannot be replayed
    /// against a session or presentation it was not recorded for.
    func discardSurfaceTransportIntent() {
        guard surfaceTransportIntent.desiredPlaying != nil
                || surfaceTransportIntent.desiredRate != nil else { return }
        surfaceTransportTask?.cancel()
        surfaceTransportTask = nil
        surfaceTransportTaskID = nil
        surfaceTransportIntent.clear()
    }

    func setRateFromSurfaceGesture(_ rate: Double) {
        surfaceTransportIntent.setRate(PlaybackModel.PlaybackSpeed(rate).value)
        applySurfaceTransportIntentWhenReady()
    }

    func setSurfaceGestureSeekPreviewActive(_ active: Bool) {
        surfaceSeekPreviewActive = active
        if active {
            invalidatePendingDisplayedImageClear()
        } else {
            settleDeferredNaturalEnd()
        }
    }

    func seekFromSurfaceGesture(to seconds: Double, wasPlaying: Bool) {
        surfaceTransportIntent.preservePlayback(
            isPlaying: wasPlaying,
            settled: surfaceTransportIsSettled
        )
        seek(to: seconds)
        applySurfaceTransportIntentWhenReady()
    }

    private func notifyNaturalPlaybackEnd() {
        if surfaceSeekPreviewActive || seekIsInProgress {
            deferredNaturalEndSessionID = activeSessionID
        } else {
            onPlaybackEnded?()
        }
    }

    private func settleDeferredNaturalEnd() {
        guard !surfaceSeekPreviewActive, !seekIsInProgress,
              let deferredSessionID = deferredNaturalEndSessionID else { return }
        deferredNaturalEndSessionID = nil
        if deferredSessionID == activeSessionID, productLifecycle == .ended, didEndNaturally {
            onPlaybackEnded?()
        }
    }

    private func applySurfaceTransportIntentWhenReady() {
        guard surfaceTransportTask == nil, let sessionID = activeSessionID else { return }
        let runtimeGeneration = observationGeneration
        let taskID = UUID()
        surfaceTransportTaskID = taskID
        surfaceTransportTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if surfaceTransportTaskID == taskID {
                    surfaceTransportTask = nil
                    surfaceTransportTaskID = nil
                }
            }
            while !Task.isCancelled, activeSessionID == sessionID,
                  observationGeneration == runtimeGeneration,
                  surfaceTransportTaskID == taskID {
                if seekIsInProgress {
                    try? await Task.sleep(for: .milliseconds(10))
                    continue
                }
                let intent = surfaceTransportIntent
                if intent.desiredPlaying == false, !surfaceTransportIsSettled {
                    SurfaceInputProbes.record(
                        "gesture.transport.pauseDropped lifecycle=\(productLifecycle.rawValue)",
                        retention: .evidence
                    )
                    if surfaceTransportIntent.revision == intent.revision {
                        surfaceTransportIntent.clear()
                    }
                    return
                }
                do {
                    if let rate = intent.desiredRate {
                        try rendererTransferCoordinator.setRate(Float(rate))
                        currentPlaybackSpeed = PlaybackModel.PlaybackSpeed(rate)
                        resetActualPlaybackSampling()
                    }
                    if let playing = intent.desiredPlaying {
                        let atEnd = productLifecycle == .ended
                            && playbackPosition.duration > 0
                            && playbackPosition.seconds >= playbackPosition.duration
                        if !atEnd {
                            try await performSpatialPlaybackTransport(
                                playing ? .resume(mediaSessionID: sessionID) : .pause(mediaSessionID: sessionID)
                            )
                        }
                    }
                } catch {
                    guard !Task.isCancelled, activeSessionID == sessionID,
                          observationGeneration == runtimeGeneration,
                          surfaceTransportTaskID == taskID else { return }
                    if controlRejectionIsBenign(error) {
                        let operationInProgress: Bool
                        if let controlError = error as? PlaybackControlError,
                           case .operationInProgress = controlError {
                            operationInProgress = true
                        } else {
                            operationInProgress = false
                        }
                        if seekIsInProgress || operationInProgress {
                            try? await Task.sleep(for: .milliseconds(10))
                            continue
                        }
                    } else {
                        fail(error)
                    }
                }
                guard surfaceTransportIntent.revision == intent.revision else { continue }
                if let rate = intent.desiredRate {
                    SurfaceInputProbes.record(
                        "gesture.rate.applied=\(rate) effectiveRate=\(currentPlaybackSpeed.value)",
                        retention: .evidence
                    )
                }
                surfaceTransportIntent.clear()
                return
            }
        }
    }

    public func setSpeed(_ speed: PlaybackModel.PlaybackSpeed) {
        resetActualPlaybackSampling()
        do {
            try rendererTransferCoordinator.setRate(Float(speed.value))
            currentPlaybackSpeed = speed
        } catch let error as RendererTransferCoordinator.TransferError {
            fail(runtimeError(for: error))
        } catch {
            fail(error)
        }
    }

    func setVolume(_ volume: Float) {
        do {
            try rendererTransferCoordinator.setVolume(volume)
            playbackVolume = volume
        } catch let error as RendererTransferCoordinator.TransferError {
            fail(runtimeError(for: error))
        } catch {
            fail(error)
        }
    }

    func setMuted(_ muted: Bool) {
        do {
            try rendererTransferCoordinator.setMuted(muted)
            playbackMuted = muted
        } catch let error as RendererTransferCoordinator.TransferError {
            fail(runtimeError(for: error))
        } catch {
            fail(error)
        }
    }

    public func selectAudioTrack(_ track: PlaybackModel.AudioTrack) async throws {
        guard let streamIndex = Int(track.id) else { return }
        do {
            try await rendererTransferCoordinator.selectAudioTrack(streamIndex: streamIndex)
        } catch let error as RendererTransferCoordinator.TransferError {
            throw runtimeError(for: error)
        }
        currentAudioTrackID = track.id
    }

    public func selectSubtitleTrack(_ track: PlaybackModel.SubtitleTrack?) async throws {
        subtitleSelectionIntent.select(track.map { .track(id: $0.id) } ?? .off)
        guard let technicalSessionID = rendererTransferCoordinator.activeDriverSessionID else {
            throw RuntimeError.noSession
        }
        let selectionRevision = subtitleSelectionIntent.revision
        do {
            try await rendererTransferCoordinator.selectSubtitleTrack(
                id: track?.id, expectedTechnicalSessionID: technicalSessionID
            )
        } catch {
            guard rendererTransferCoordinator.activeDriverSessionID == technicalSessionID else {
                throw CancellationError()
            }
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            if let track, track.id.hasPrefix("external.subtitle.") {
                refreshSubtitleTracks()
                logger.error(
                    "external subtitle selection failed track=\(track.id, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
                return
            }
            if let error = error as? RendererTransferCoordinator.TransferError {
                throw runtimeError(for: error)
            }
            throw error
        }
        guard rendererTransferCoordinator.activeDriverSessionID == technicalSessionID else {
            throw CancellationError()
        }
        if subtitleSelectionIntent.revision != selectionRevision {
            try await applySubtitleSelectionIntent(technicalSessionID: technicalSessionID)
        }
        refreshSubtitleTracks()
    }

    public func restoreSubtitleSelection(_ preference: SubtitleTrackSelectionPreference?) async throws {
        subtitleSelectionIntent.restore(preference)
        guard let technicalSessionID = rendererTransferCoordinator.activeDriverSessionID else { return }
        try await applySubtitleSelectionIntent(technicalSessionID: technicalSessionID)
    }

    private func applySubtitleSelectionIntent(technicalSessionID: String) async throws {
        guard rendererTransferCoordinator.activeDriverSessionID == technicalSessionID else { return }
        let selectionRevision = subtitleSelectionIntent.revision
        let preference = subtitleSelectionIntent.preference
        let trackID = subtitleSelectionIntent.trackID(in: availableSubtitleTracks)
        guard preference == .off || trackID != nil else { return }
        let previousTrackID = rendererTransferCoordinator.selectedSubtitleTrackID
        guard trackID != previousTrackID else { return }
        try await rendererTransferCoordinator.selectSubtitleTrack(
            id: trackID, expectedTechnicalSessionID: technicalSessionID
        )
        guard rendererTransferCoordinator.activeDriverSessionID == technicalSessionID else { return }
        if subtitleSelectionIntent.revision != selectionRevision {
            try await applySubtitleSelectionIntent(technicalSessionID: technicalSessionID)
            return
        }
        refreshSubtitleTracks()
        if previousTrackID != currentSubtitleTrackID {
            emitPlaybackObservation(.subtitleSelectionChanged)
        }
    }

    private func refreshSubtitleTracks() {
        guard rendererTransferCoordinator.hasActiveDriver else { return }
        let previousTrackID = currentSubtitleTrackID
        availableSubtitleTracks = rendererTransferCoordinator.availableSubtitleTracks.map(Self.subtitleTrack)
        currentSubtitleTrackID = rendererTransferCoordinator.selectedSubtitleTrackID
        if let previousTrackID, previousTrackID != currentSubtitleTrackID,
           !availableSubtitleTracks.contains(where: { $0.id == previousTrackID }) {
            emitPlaybackObservation(.subtitleSelectionChanged)
        }
        activeSubtitleCues = rendererTransferCoordinator.activeSubtitleCues
        activeSubtitleFrame = rendererTransferCoordinator.activeSubtitleFrame
    }

    private func startAutomaticExternalSubtitles(
        on driver: PlaybackMediaSessionDriver,
        logicalSessionID: String
    ) {
        guard let request = currentLaunchRequest,
              rendererTransferCoordinator.isActive(driver) else { return }
        let openGeneration = generation
        let epoch = externalSubtitleTaskEpoch
        for source in request.externalSubtitleSources
            where externalSubtitleSourcesByID[source.id] == nil
                && !failedExternalSubtitleSourceIDs.contains(source.id) {
            externalSubtitleSourcesByID[source.id] = source
        }
        for source in Array(externalSubtitleSourcesByID.values) {
            startExternalSubtitle(source, on: driver, logicalSessionID: logicalSessionID)
        }
        guard !externalSubtitleDiscoveryCompleted,
              externalSubtitleDiscoveryTask == nil,
              let discovery = request.externalSubtitleDiscovery else { return }
        externalSubtitleDiscoveryTask = Task { [weak self] in
            do {
                let sources = try await discovery.resolve(discardingLateSources: { [weak self] sources in
                    for source in sources {
                        if let self {
                            self.releaseExternalSubtitleIfUnowned(source)
                        } else {
                            source.accessLease?.release()
                            source.byteStreamHandle?.release()
                        }
                    }
                })
                guard let self else {
                    for source in sources {
                        source.accessLease?.release()
                        source.byteStreamHandle?.release()
                    }
                    return
                }
                guard self.subtitleTaskIsCurrent(
                    driver: driver, logicalSessionID: logicalSessionID,
                    generation: openGeneration, epoch: epoch
                ) else {
                    for source in sources { self.releaseExternalSubtitleIfUnowned(source) }
                    return
                }
                self.externalSubtitleDiscoveryCompleted = true
                self.externalSubtitleDiscoveryTask = nil
                for source in sources {
                    if self.externalSubtitleSourcesByID[source.id] != nil
                        || self.failedExternalSubtitleSourceIDs.contains(source.id) {
                        self.releaseExternalSubtitleIfUnowned(source)
                        continue
                    }
                    self.externalSubtitleSourcesByID[source.id] = source
                    self.startExternalSubtitle(source, on: driver, logicalSessionID: logicalSessionID)
                }
            } catch {
                guard let self,
                      self.subtitleTaskIsCurrent(
                        driver: driver, logicalSessionID: logicalSessionID,
                        generation: openGeneration, epoch: epoch
                      ) else { return }
                self.externalSubtitleDiscoveryCompleted = true
                self.externalSubtitleDiscoveryTask = nil
                if error is CancellationError { return }
                if case ExternalSubtitleDiscovery.DiscoveryError.deadlineExceeded = error {
                    self.logger.error("external subtitle discovery deadline exceeded; cancellation requested; late results discarded")
                } else {
                    self.logger.error(
                        "external subtitle discovery failed error=\(String(describing: error), privacy: .public)"
                    )
                }
            }
        }
    }

    private func startExternalSubtitle(
        _ source: ResolvedExternalSubtitleSource,
        on driver: PlaybackMediaSessionDriver,
        logicalSessionID: String
    ) {
        guard externalSubtitleTasks[source.id] == nil,
              !failedExternalSubtitleSourceIDs.contains(source.id) else { return }
        let openGeneration = generation
        let epoch = externalSubtitleTaskEpoch
        externalSubtitleTasks[source.id] = Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard source.accessLease?.ensureActive() != false else {
                    throw RuntimeError.sourceAccessUnavailable
                }
                try Task.checkCancellation()
                _ = try await driver.addExternalSubtitleSource(
                    PlaybackExternalSubtitleSource(
                        id: source.id, url: source.url, displayName: source.displayName
                    )
                )
                guard let self,
                      self.subtitleTaskIsCurrent(
                        driver: driver, logicalSessionID: logicalSessionID,
                        generation: openGeneration, epoch: epoch
                      ) else { return }
                self.refreshSubtitleTracks()
                do {
                    if let technicalSessionID = driver.sessionID {
                        try await self.applySubtitleSelectionIntent(technicalSessionID: technicalSessionID)
                    }
                } catch {
                    self.logger.error(
                        "saved subtitle selection failed error=\(error.localizedDescription, privacy: .public)"
                    )
                }
                guard self.subtitleTaskIsCurrent(
                    driver: driver, logicalSessionID: logicalSessionID,
                    generation: openGeneration, epoch: epoch
                ) else { return }
                self.externalSubtitleTasks[source.id] = nil
            } catch {
                guard let self,
                      self.subtitleTaskIsCurrent(
                        driver: driver, logicalSessionID: logicalSessionID,
                        generation: openGeneration, epoch: epoch
                      ) else { return }
                self.externalSubtitleTasks[source.id] = nil
                self.externalSubtitleSourcesByID[source.id] = nil
                self.failedExternalSubtitleSourceIDs.insert(source.id)
                self.releaseExternalSubtitleIfUnowned(source)
                if error is CancellationError { return }
                self.logger.error(
                    "external subtitle load failed source=\(source.displayName, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private func subtitleTaskIsCurrent(
        driver: PlaybackMediaSessionDriver,
        logicalSessionID: String,
        generation expectedGeneration: Int,
        epoch: UInt64
    ) -> Bool {
        generation == expectedGeneration && activeSessionID == logicalSessionID
            && externalSubtitleTaskEpoch == epoch && rendererTransferCoordinator.isActive(driver)
            && !Task.isCancelled
    }

    private func cancelAutomaticExternalSubtitles() {
        externalSubtitleTaskEpoch &+= 1
        externalSubtitleDiscoveryTask?.cancel()
        externalSubtitleDiscoveryTask = nil
        for task in externalSubtitleTasks.values { task.cancel() }
        externalSubtitleTasks = [:]
    }

    private func releaseExternalSubtitleIfUnowned(_ source: ResolvedExternalSubtitleSource) {
        let owned = Array(externalSubtitleSourcesByID.values)
            + (currentLaunchRequest?.externalSubtitleSources ?? [])
        if let access = source.accessLease,
           access !== currentLaunchRequest?.sourceAccess,
           !owned.contains(where: { $0.accessLease === access }) {
            access.release()
        }
        if let handle = source.byteStreamHandle,
           handle !== currentLaunchRequest?.source.byteStreamHandle,
           !owned.contains(where: { $0.byteStreamHandle === handle }) {
            handle.release()
        }
    }

    public func replay() {
        resetActualPlaybackSampling()
        invalidatePendingDisplayedImageClear()
        let playbackObservationGeneration = observationGeneration
        Task { [weak self] in
            guard let self else { return }
            do {
                try await audioSessionLifecycle.activateIfNeeded(
                    hasAudio: !availableAudioTracks.isEmpty
                )
                recordAudioSessionFact()
                try await rendererTransferCoordinator.seek(
                    to: .zero,
                    after: PlaybackAfterSeekBehavior.play
                )
                emitPlaybackObservation(
                    .seekCompleted(positionSeconds: 0),
                    generation: playbackObservationGeneration
                )
                try rendererTransferCoordinator.play()
            } catch let error as PlaybackControlError {
                if case .seekSuperseded = error { return }
                fail(error)
            } catch {
                fail(error)
            }
        }
    }

    public func frameStepForward() {
        guard mediaKind == .video else { return }
        frameStep(direction: 1)
    }
    public func frameStepBackward() {
        guard mediaKind == .video else { return }
        frameStep(direction: -1)
    }

    func adoptUserFormat(
        projection: MediaFormatInterpreter.Projection,
        horizontalFieldOfViewDegrees: Int?,
        stereo: PlaybackModel.StereoLayout,
        usesDolbyVisionFallback: Bool
    ) {
        publishFormat(
            projection: projection,
            horizontalFieldOfViewDegrees: horizontalFieldOfViewDegrees,
            stereo: stereo,
            usesDolbyVisionFallback: usesDolbyVisionFallback
        )
        technicalSessionFormatReplacementIsPending =
            technicalSessionMediaFormatInterpretation != effectiveMediaFormatInterpretation
        #if DEBUG
            if technicalSessionFormatReplacementIsPending {
                playbackFormatSwitchHandler?()
            }
        #endif
        effectiveVideoFormatRevision = nil
    }

    public func useSourceFormat() async throws {
        guard mediaKind == .video else {
            throw RuntimeError.audioOnlyRequiresWindowPresentation
        }
        publishSourceFormat()
        technicalSessionFormatReplacementIsPending =
            technicalSessionMediaFormatInterpretation != effectiveMediaFormatInterpretation
        #if DEBUG
            if technicalSessionFormatReplacementIsPending {
                playbackFormatSwitchHandler?()
            }
        #endif
        effectiveVideoFormatRevision = nil
    }

    public func prepareTechnicalSessionForPresentationConversion() async throws {
        guard mediaKind == .video else {
            throw RuntimeError.audioOnlyRequiresWindowPresentation
        }
        let interval = signposter.beginInterval("ReplaceTechnicalPlaybackSession")
        defer { signposter.endInterval("ReplaceTechnicalPlaybackSession", interval) }
        guard rendererTransferCoordinator.transferIsInFlight == false else {
            throw RuntimeError.rendererTransferPending
        }
        if externalVideoSessionID != nil {
            guard externalVideoRendererRebuild != nil else {
                throw RuntimeError.noSession
            }
            technicalSessionReplacementStage = .installingRenderer
            beginOpeningForActiveTechnicalSession()
            return
        }
        guard let request = currentLaunchRequest,
              let logicalSessionID = activeSessionID,
              let sourceTechnicalSessionID = rendererTransferCoordinator.activeSessionID else {
            throw RuntimeError.noSession
        }

        if technicalSessionFormatReplacementIsPending == false,
           rendererTransferCoordinator.activeDriverSessionID != nil {
            do {
                try rendererTransferCoordinator.beginTransfer(
                    generation: generation,
                    logicalSessionID: logicalSessionID,
                    sourceTechnicalSessionID: sourceTechnicalSessionID,
                    mode: .rendererGraph
                )
                try rendererTransferCoordinator.finishRendererGraphPreparation(
                    generation: generation,
                    logicalSessionID: logicalSessionID,
                    sourceTechnicalSessionID: sourceTechnicalSessionID
                )
            } catch let error as RendererTransferCoordinator.TransferError {
                throw runtimeError(for: error)
            }
            technicalSessionReplacementStage = .installingRenderer
            beginOpeningForActiveTechnicalSession()
            return
        }
        technicalSessionReplacementStage = .openingReplacement
        beginOpeningForActiveTechnicalSession()

        generation += 1
        let replacementGeneration = generation
        do {
            try rendererTransferCoordinator.beginTransfer(
                generation: replacementGeneration,
                logicalSessionID: logicalSessionID,
                sourceTechnicalSessionID: sourceTechnicalSessionID,
                mode: .technicalSession
            )
        } catch let error as RendererTransferCoordinator.TransferError {
            throw runtimeError(for: error)
        }
        guard let key = rendererTransferCoordinator.inFlightTransferKey else {
            throw RuntimeError.noSession
        }
        let startTimeSeconds = max(0, playbackPosition.seconds)
        let speed = currentPlaybackSpeed
        let selectedAudioTrackID = currentAudioTrackID
        var restoredAudioTrackID = selectedAudioTrackID
        let selectedSubtitleTrackID = currentSubtitleTrackID

        let replacementDriver = PlaybackMediaSessionDriver()
        var replacementWasAdopted = false
        openingTechnicalSessionDriver = replacementDriver
        defer {
            if openingTechnicalSessionDriver === replacementDriver {
                openingTechnicalSessionDriver = nil
            }
        }
        do {
            let replacement = try await replacementDriver.open(
                .init(
                    url: request.url,
                    contentSelection: request.contentSelection,
                    discStreamLanguages: request.discStreamLanguages,
                    startTime: CMTime(
                        seconds: startTimeSeconds,
                        preferredTimescale: 60_000
                    ),
                    startsPaused: true,
                    initialRate: Float(speed.value),
                    sourceTransport: request.source.playbackCoreTransport,
                    stereoOverride: usesSourceFormat ? nil : selectedStereoLayout,
                    projectionOverride: usesSourceFormat ? nil : selectedProjectionType,
                    horizontalFieldOfViewDegrees: usesSourceFormat
                        ? nil
                        : selectedHorizontalFieldOfViewDegrees,
                    usesDolbyVisionFallback: usesDolbyVisionFallback,
                    provenance: "presentationConversionPrepared",
                    accessRequirement: request.url.isFileURL
                        ? "securityScopedFile"
                        : "networkSource"
                )
            )
            #if DEBUG
                installPlaybackSwitchSampleHandler(
                    on: replacementDriver,
                    byteStreamHandle: request.source.byteStreamHandle
                )
            #endif
            guard generation == replacementGeneration,
                  activeSessionID == logicalSessionID else {
                await replacementDriver.close(clearSource: false)
                throw RuntimeError.mediaSessionChanged
            }

            if let selectedAudioTrackID,
               let streamIndex = Int(selectedAudioTrackID),
               replacementDriver.availableAudioTracks.contains(where: {
                   $0.streamIndex == streamIndex
               }) {
                technicalSessionReplacementStage = .restoringAudioTrack
                do {
                    try await replacementDriver.selectAudioTrack(streamIndex: streamIndex)
                } catch {
                    restoredAudioTrackID = replacementDriver.selectedAudioStreamIndex
                        .map(String.init)
                    SurfaceInputProbes.record(
                        "replacementAudioTrackRestoreFailed"
                            + " requested=\(selectedAudioTrackID)"
                            + " restored=\(restoredAudioTrackID ?? "none")"
                            + " reason=\(error.localizedDescription)",
                        retention: .evidence
                    )
                }
            }
            if let selectedSubtitleTrackID,
               replacementDriver.availableSubtitleTracks.contains(where: {
                   $0.id == selectedSubtitleTrackID
               }) {
                technicalSessionReplacementStage = .restoringSubtitleTrack
                try await replacementDriver.selectSubtitleTrack(id: selectedSubtitleTrackID)
            }
            try replacementDriver.setVolume(playbackVolume)
            try replacementDriver.setMuted(playbackMuted)
            try rendererTransferCoordinator.finishTechnicalSessionPreparation(
                key: key,
                replacement: .init(
                    resource: replacement.resource,
                    speed: speed,
                    selectedAudioTrackID: restoredAudioTrackID,
                    selectedSubtitleTrackID: selectedSubtitleTrackID
                )
            )
            replacementWasAdopted = true
            technicalSessionReplacementStage = .installingRenderer
            logger.info(
                "replacement technical session prepared logical=\(logicalSessionID, privacy: .public) technical=\(replacement.resource.sessionID, privacy: .public)"
            )
        } catch {
            _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            if replacementWasAdopted == false {
                await replacementDriver.close(clearSource: false)
            }
            technicalSessionReplacementStage = .failed
            if let transferError = error as? RendererTransferCoordinator.TransferError {
                throw runtimeError(for: transferError)
            }
            throw error
        }
    }

    public func activatePreparedTechnicalSessionReplacement() async throws {
        if externalVideoSessionID != nil {
            try activateExternalRendererReplacement()
            return
        }
        if rendererTransferCoordinator.preparedTechnicalSession == nil,
           rendererTransferCoordinator.phase == .prepared {
            try await activateReplacementRendererGraph()
            return
        }
        guard let prepared = rendererTransferCoordinator.preparedTechnicalSession,
              let key = rendererTransferCoordinator.preparedTransferKey else {
            throw RuntimeError.noSession
        }
        guard let sourceTechnicalSessionID =
                rendererTransferCoordinator.activeDriverSessionID else {
            _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            technicalSessionReplacementStage = .failed
            throw RuntimeError.mediaSessionChanged
        }
        guard generation == key.generation,
              activeSessionID == key.logicalSessionID,
              sourceTechnicalSessionID == key.sourceTechnicalSessionID,
              rendererTransferCoordinator.preparedSessionIsActivatable else {
            _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            technicalSessionReplacementStage = .failed
            throw RuntimeError.mediaSessionChanged
        }

        let initiallyEndedContinuity = rendererTransferCoordinator.endedContinuity
        let naturalEndNotificationWasPublished =
            productLifecycle == .ended && didEndNaturally
        do {
            try await rendererTransferCoordinator.suspendPreparedVideoSampleDelivery()
            if productLifecycle == .playing {
                try rendererTransferCoordinator.pause()
            }
        } catch {
            _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            technicalSessionReplacementStage = .failed
            throw error
        }
        guard let cutoverTime = rendererTransferCoordinator.currentTime() else {
            _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            technicalSessionReplacementStage = .failed
            throw RuntimeError.mediaSessionChanged
        }
        let sourcePresentation = attachedPresentation
        let endedContinuity = rendererTransferCoordinator.endedContinuity
            ?? initiallyEndedContinuity

        guard generation == key.generation,
              activeSessionID == key.logicalSessionID,
              rendererTransferCoordinator.activeDriverSessionID
                == sourceTechnicalSessionID,
              rendererTransferCoordinator.preparedSessionIsActivatable else {
            _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            technicalSessionReplacementStage = .failed
            throw RuntimeError.mediaSessionChanged
        }

        cancelAutomaticExternalSubtitles()
        if subtitleSelectionIntent.preference == nil, let selectedSubtitleTrackID = currentSubtitleTrackID {
            subtitleSelectionIntent.restore(.track(id: selectedSubtitleTrackID))
        }
        let activation: RendererTransferCoordinator.Activation
        do {
            activation = try rendererTransferCoordinator.activateTechnicalSession(
                key: key,
                cutoverTime: cutoverTime,
                endedContinuity: endedContinuity,
                sourcePresentation: sourcePresentation,
                naturalEndNotificationWasPublished:
                    naturalEndNotificationWasPublished,
                beforeCutover: { detach() }
            )
        } catch let error as RendererTransferCoordinator.TransferError {
            _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            technicalSessionReplacementStage = .failed
            throw runtimeError(for: error)
        }
        guard let activatedDriver = activation.activeResource.driver else {
            _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            technicalSessionReplacementStage = .failed
            throw RuntimeError.noSession
        }
        bindDriverCallbacks(to: activatedDriver)
        activeSourceReadFailureSequence = currentLaunchRequest?.source.byteStreamHandle?
            .latestReadFailure()?.sequence ?? 0
        activeTechnicalSessionID = activation.activeResource.sessionID
        beginOpeningForActiveTechnicalSession()
        videoRendererIsPublished = true
        publishRendererTransferObservation()
        clearVideoComponentBindingObservation()
        presentationState = .placeholder
        startsWhenAttached = true
        firstAttachedPresentationForActiveTechnicalSession = nil
        videoComponentRevision &+= 1
        effectiveVideoFormatRevision = nil
        technicalSessionMediaFormatInterpretation = effectiveMediaFormatInterpretation
        technicalSessionFormatReplacementIsPending = false
        currentPlaybackSpeed = prepared.speed
        availableAudioTracks = activatedDriver.availableAudioTracks.map {
            Self.audioTrack(
                $0,
                isDefault: String($0.streamIndex) == prepared.selectedAudioTrackID
            )
        }
        currentAudioTrackID = activatedDriver.selectedAudioStreamIndex
            .map(String.init)
        availableSubtitleTracks = activatedDriver.availableSubtitleTracks
            .map(Self.subtitleTrack)
        currentSubtitleTrackID = activatedDriver.selectedSubtitleTrackID
        activeSubtitleCues = activatedDriver.activeSubtitleCues
        activeSubtitleFrame = activatedDriver.activeSubtitleFrame
        do {
            try await applySubtitleSelectionIntent(technicalSessionID: activation.activeResource.sessionID)
        } catch {
            logger.error(
                "replacement subtitle selection failed error=\(error.localizedDescription, privacy: .public)"
            )
        }
        startAutomaticExternalSubtitles(on: activatedDriver, logicalSessionID: key.logicalSessionID)
        if case .ended(let continuity) = activation.continuity,
           let snapshot = currentCutoverSnapshot() {
            adoptEndedContinuity(continuity, cutover: snapshot)
        }
        receive(activatedDriver.status, from: activatedDriver)
        receive(activatedDriver.diagnostics)
        logger.info(
            "prepared technical session activated logical=\(key.logicalSessionID, privacy: .public) technical=\(activation.activeResource.sessionID, privacy: .public)"
        )
    }

    private func activateReplacementRendererGraph() async throws {
        guard let key = rendererTransferCoordinator.preparedTransferKey else {
            throw RuntimeError.noSession
        }
        guard let sourceTechnicalSessionID =
                rendererTransferCoordinator.activeDriverSessionID,
              let logicalSessionID = activeSessionID else {
            _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            technicalSessionReplacementStage = .failed
            throw RuntimeError.mediaSessionChanged
        }
        guard generation == key.generation,
              logicalSessionID == key.logicalSessionID,
              sourceTechnicalSessionID == key.sourceTechnicalSessionID else {
            _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            technicalSessionReplacementStage = .failed
            throw RuntimeError.mediaSessionChanged
        }
        let initiallyEndedContinuity = rendererTransferCoordinator.endedContinuity
        let naturalEndNotificationWasPublished =
            productLifecycle == .ended && didEndNaturally
        do {
            if productLifecycle == .playing {
                try rendererTransferCoordinator.pause()
            }
        } catch {
            _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            technicalSessionReplacementStage = .failed
            throw error
        }
        guard let cutoverTime = rendererTransferCoordinator.currentTime() else {
            _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            technicalSessionReplacementStage = .failed
            throw RuntimeError.mediaSessionChanged
        }
        let sourcePresentation = attachedPresentation
        let endedContinuity = rendererTransferCoordinator.endedContinuity
            ?? initiallyEndedContinuity

        let replacement = try await rendererTransferCoordinator
            .replaceActiveVideoRendererGraph()
        guard generation == key.generation,
              activeSessionID == logicalSessionID,
              rendererTransferCoordinator.activeDriverSessionID
                == sourceTechnicalSessionID else {
            if await rendererTransferCoordinator.abandonInstalledRendererGraph(
                key: key,
                replacement: replacement
            ) == false {
                await rendererTransferCoordinator
                    .retireActiveDepartingVideoRendererGraph()
                _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            }
            videoRendererIsPublished = mediaKind == .video
            videoComponentRevision &+= 1
            effectiveVideoFormatRevision = nil
            publishRendererTransferObservation()
            clearVideoComponentBindingObservation()
            technicalSessionReplacementStage = .failed
            throw RuntimeError.mediaSessionChanged
        }

        let activation: RendererTransferCoordinator.Activation
        do {
            activation = try rendererTransferCoordinator.activateRendererGraph(
                key: key,
                replacement: replacement,
                cutoverTime: cutoverTime,
                endedContinuity: endedContinuity,
                sourcePresentation: sourcePresentation,
                naturalEndNotificationWasPublished:
                    naturalEndNotificationWasPublished,
                beforeCutover: { detach() }
            )
        } catch let error as RendererTransferCoordinator.TransferError {
            if await rendererTransferCoordinator.abandonInstalledRendererGraph(
                key: key,
                replacement: replacement
            ) == false {
                await rendererTransferCoordinator
                    .retireActiveDepartingVideoRendererGraph()
                _ = await rendererTransferCoordinator.cancelPreparedTransfer()
            }
            videoRendererIsPublished = mediaKind == .video
            videoComponentRevision &+= 1
            effectiveVideoFormatRevision = nil
            publishRendererTransferObservation()
            clearVideoComponentBindingObservation()
            technicalSessionReplacementStage = .failed
            throw runtimeError(for: error)
        }
        videoRendererIsPublished = true
        beginOpeningForActiveTechnicalSession()
        publishRendererTransferObservation()
        clearVideoComponentBindingObservation()
        presentationState = .placeholder
        startsWhenAttached = true
        firstAttachedPresentationForActiveTechnicalSession = nil
        videoComponentRevision &+= 1
        effectiveVideoFormatRevision = nil
        if case .ended(let continuity) = activation.continuity,
           let snapshot = currentCutoverSnapshot() {
            adoptEndedContinuity(continuity, cutover: snapshot)
        }
        logger.info(
            "replacement renderer graph activated logical=\(logicalSessionID, privacy: .public) technical=\(sourceTechnicalSessionID, privacy: .public)"
        )
    }

    public func rebaseActivatedTechnicalSessionReplacement(
        to presentation: PlaybackPresentation
    ) async throws {
        if externalVideoSessionID != nil {
            try await awaitExternalRendererTargetSettlement(to: presentation)
            technicalSessionReplacementStage = .completed
            return
        }
        guard let cutover = currentCutoverSnapshot() else {
            throw RuntimeError.noSession
        }
        let clock = ContinuousClock()
        let startedAt = clock.now
        while replacementRendererTargetIsCurrent(for: presentation) == false {
            guard cutoverIsCurrent(cutover) else {
                throw RuntimeError.mediaSessionChanged
            }
            guard clock.now - startedAt < Self.presentationSettlementDeadline else {
                throw RuntimeError.presentationDidNotSettle(presentation)
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard cutoverIsCurrent(cutover) else {
            throw RuntimeError.mediaSessionChanged
        }
        observeEndedContinuityIfAvailable(for: cutover)
        if Self.shouldRetireDepartingTechnicalSessionBeforeDelivery(
            from: cutover.sourcePresentation,
            to: presentation
        ) {
            do {
                if try await rendererTransferCoordinator.retireDepartingBeforeDelivery(
                    for: cutover.token
                ) == .technicalSession {
                    logger.info(
                        "departing technical session retired before replacement delivery"
                    )
                }
            } catch let error as RendererTransferCoordinator.TransferError {
                throw runtimeError(for: error)
            }
        }
        try await reconcileAndDeliverTechnicalSessionReplacementIfNeeded(
            cutover: cutover
        )
        guard cutoverIsCurrent(cutover) else {
            throw RuntimeError.mediaSessionChanged
        }
        technicalSessionReplacementStage = .completed
    }

    public func retireDepartingTechnicalSessionAfterSceneDisappearance() async {
        let cutover = currentCutoverSnapshot()
        let departure = await rendererTransferCoordinator
            .retireDepartingAfterSceneDisappearance()
        if let cutover, departure != nil {
            completeTechnicalSessionReplacementAfterSettlement(cutover: cutover)
        }
        switch departure {
        case .rendererGraph:
            logger.info("departing renderer graph retired after source Scene disappeared")
        case .technicalSession:
            logger.info("departing technical session retired after source Scene disappeared")
        case nil:
            break
        }
    }

    static func shouldRetireDepartingTechnicalSessionBeforeDelivery(
        from sourcePresentation: PlaybackPresentation?,
        to targetPresentation: PlaybackPresentation
    ) -> Bool {
        sourcePresentation == .portal && targetPresentation == .panorama
    }

    /// Installs the renderer graph an externally driven session rebuilt for the
    /// target presentation root. The runtime has no technical session to replace
    /// there, so it adopts the new graph and lets the target root claim it.
    private func activateExternalRendererReplacement() throws {
        guard let sessionID = externalVideoSessionID,
              let rebuild = externalVideoRendererRebuild,
              let renderer = rebuild() else {
            throw RuntimeError.noSession
        }
        guard externalVideoSessionID == sessionID else {
            throw RuntimeError.mediaSessionChanged
        }
        if rendererTransferCoordinator.activeRenderer !== renderer.renderer {
            do {
                try rendererTransferCoordinator.installActive(
                    .init(externallyDrivenSessionID: sessionID, renderer: renderer.renderer)
                )
            } catch let error as RendererTransferCoordinator.TransferError {
                throw runtimeError(for: error)
            }
            rendererTransferCoordinator.invalidatePresentationState()
        }
        detach()
        videoRendererIsPublished = true
        publishRendererTransferObservation()
        clearVideoComponentBindingObservation()
        presentationState = .placeholder
        startsWhenAttached = true
        firstAttachedPresentationForActiveTechnicalSession = nil
        videoComponentRevision &+= 1
        effectiveVideoFormatRevision = nil
        technicalSessionReplacementStage = .installingRenderer
        beginOpeningForActiveTechnicalSession()
    }

    /// Waits until the target presentation root holds the rebuilt renderer graph.
    private func awaitExternalRendererTargetSettlement(
        to presentation: PlaybackPresentation
    ) async throws {
        let sessionID = externalVideoSessionID
        let clock = ContinuousClock()
        let startedAt = clock.now
        while replacementRendererTargetIsCurrent(for: presentation) == false {
            guard externalVideoSessionID == sessionID else {
                throw RuntimeError.mediaSessionChanged
            }
            guard clock.now - startedAt < Self.presentationSettlementDeadline else {
                throw RuntimeError.presentationDidNotSettle(presentation)
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard externalVideoSessionID == sessionID else {
            throw RuntimeError.mediaSessionChanged
        }
    }

    public func cancelPreparedTechnicalSessionReplacement() async {
        if await rendererTransferCoordinator.cancelPreparedTransfer() {
            technicalSessionReplacementStage = .failed
        }
    }

    public func recoverAbortedTechnicalSessionReplacement() async {
        guard await rendererTransferCoordinator.recoverAbortedCutover() else { return }
        technicalSessionReplacementStage = .failed
    }

    public func interruptPreparedTechnicalSessionReplacement() {
        openingTechnicalSessionDriver?.interruptInFlightOpen()
    }

    public func rebuildTechnicalSessionForCurrentPresentation() async throws {
        guard technicalSessionFormatReplacementIsPending else { return }
        guard let presentation = attachedPresentation,
              let logicalSessionID = activeSessionID else {
            throw RuntimeError.noSession
        }
        let restoresPlayingIntent = productLifecycle == .playing

        try await prepareTechnicalSessionForPresentationConversion()
        try await activatePreparedTechnicalSessionReplacement()
        try await rebaseActivatedTechnicalSessionReplacement(to: presentation)
        if restoresPlayingIntent, productLifecycle != .ended {
            try await performSpatialPlaybackTransport(
                .resume(mediaSessionID: logicalSessionID)
            )
        }
        guard await waitUntilPresentationSettled(to: presentation) else {
            throw RuntimeError.presentationDidNotSettle(presentation)
        }
        await retireDepartingTechnicalSessionAfterSceneDisappearance()
    }

    private func publishFormat(
        projection: MediaFormatInterpreter.Projection,
        horizontalFieldOfViewDegrees: Int?,
        stereo: PlaybackModel.StereoLayout,
        usesDolbyVisionFallback: Bool
    ) {
        selectedProjectionType = projection
        selectedHorizontalFieldOfViewDegrees = horizontalFieldOfViewDegrees
        selectedStereoLayout = stereo
        self.usesDolbyVisionFallback = usesDolbyVisionFallback
        usesSourceFormat = false
        mediaFormatIsKnown = true
    }

    func publishEffectiveFormatAfterSourceDiscovery(
        _ initialFormat: MediaFormat?
    ) {
        guard let initialFormat else {
            publishSourceFormat()
            return
        }
        publishFormat(
            projection: MediaFormatInterpreter.playbackProjection(
                from: initialFormat.projection
            ),
            horizontalFieldOfViewDegrees: initialFormat.horizontalFieldOfViewDegrees,
            stereo: MediaFormatInterpreter.playbackStereoLayout(
                from: initialFormat.stereoLayout
            ),
            usesDolbyVisionFallback: initialFormat.usesDolbyVisionFallback
        )
    }

    private func publishSourceFormat() {
        selectedProjectionType = MediaFormatInterpreter.sourceFormat(
            contentKind: sourceVideoContentKind,
            stereoLayout: sourceStereoLayout
        ).projection
        selectedHorizontalFieldOfViewDegrees = nil
        selectedStereoLayout = sourceStereoLayout
        usesDolbyVisionFallback = false
        usesSourceFormat = true
        mediaFormatIsKnown = sourceMediaFormatIsCaptured
    }

    private func publishSourceMediaFormat(
        _ sourceFormat: SourceMediaFormatFact,
        isCaptured: Bool
    ) {
        sourceVideoContentKind = sourceFormat.contentKind
        sourceStereoLayout = sourceFormat.stereoLayout
        sourceMediaFormatIsCaptured = isCaptured
        if usesSourceFormat {
            publishSourceFormat()
        }
    }

    public func videoRendererTargetDidBind(
        revision: UInt64,
        entityID: String
    ) {
        guard let binding = rendererTransferCoordinator.recordRendererTargetBinding(
            revision: revision,
            currentRevision: videoComponentRevision,
            entityID: entityID
        ) else { return }
        publishRendererTransferObservation()
        if let previousEntityID = binding.previousEntityID,
           previousEntityID != entityID {
            logger.error(
                "video renderer target identity changed within one playback session previous=\(previousEntityID, privacy: .public) current=\(entityID, privacy: .public)"
            )
        }
    }

    public func leavePlayback(reason: PlaybackLeaveReason) {
        endExternalVideoSessionIfHeld()
        beginStop(leaveReason: reason, releasingSourceAccess: true)
    }

    public func leavePlaybackAndWait(reason: PlaybackLeaveReason) async {
        endExternalVideoSessionIfHeld()
        let closeTask = beginStop(leaveReason: reason, releasingSourceAccess: true)
        await closeTask?.value
    }

    /// An externally driven session has no launch request to leave, so stopping
    /// playback ends it: its owner hears about it and stops its own session.
    private func endExternalVideoSessionIfHeld() {
        guard externalVideoSessionID != nil else { return }
        endExternalVideoSession()
    }

    public func stopForNextRequest(releasingSourceAccess: Bool) {
        beginStop(leaveReason: nil, releasingSourceAccess: releasingSourceAccess)
    }

    public func recordPlaybackHost(_ host: PlaybackHost) {
        playbackHost = host
        guard case .playing = residency else { return }
        residency = .playing(host: host)
    }

    public func displayedArtworkImage() -> CGImage? {
        guard activeSessionID != nil else { return nil }
        return rendererTransferCoordinator.displayedArtworkImage()
    }

    @discardableResult
    private func beginStop(
        leaveReason: PlaybackLeaveReason?,
        releasingSourceAccess: Bool
    ) -> Task<Void, Never>? {
        deferredNaturalEndSessionID = nil
        sharedSurfaceGestureController?.cancel()
        seekIntentGeneration &+= 1
        seekIsInProgress = false
        surfaceTransportTask?.cancel()
        surfaceTransportTask = nil
        surfaceTransportTaskID = nil
        surfaceTransportIntent.clear()
        surfaceSeekPreviewActive = false
        displayCriteria.clear()
        if let leaveReason {
            switch residency {
            case .browsing:
                break
            case .playing, .closing:
                residency = .closing(since: ContinuousClock.now, reason: leaveReason)
            }
        }
        SurfaceInputProbes.record(
            "rendererOwnership.stop"
                + " holder=\(rendererConsumerPresentation?.rawValue ?? "none")"
                + "/\(Self.probeEntity(rendererConsumerEntityID))"
                + " renderer=\(renderer == nil ? "none" : "present")",
            retention: .evidence
        )
        if currentLaunchRequest != nil {
            emitPlaybackObservation(.stopped)
        }
        generation += 1
        cancelAutomaticExternalSubtitles()
        startsWhenAttached = false
        resetFrameStepping()
        detach()
        let sourceAccess = releasingSourceAccess
            ? currentLaunchRequest?.sourceAccess
            : nil
        if releasingSourceAccess {
            currentLaunchRequest?.source.byteStreamHandle?.release()
        }
        let subtitleSources = Array(externalSubtitleSourcesByID.values)
            + (currentLaunchRequest?.externalSubtitleSources ?? [])
        var seenHandles = Set<ObjectIdentifier>()
        let externalSubtitleHandles = releasingSourceAccess
            ? subtitleSources.compactMap(\.byteStreamHandle).filter {
                seenHandles.insert(ObjectIdentifier($0)).inserted
            } : []
        var seenAccesses = Set<ObjectIdentifier>()
        let externalSubtitleAccesses = subtitleSources.compactMap(\.accessLease).filter {
            seenAccesses.insert(ObjectIdentifier($0)).inserted
        }
        externalSubtitleSourcesByID = [:]
        externalSubtitleDiscoveryCompleted = false
        failedExternalSubtitleSourceIDs = []
        let hadActiveDriver = rendererTransferCoordinator.hasActiveDriver
        let rendererCloseTask = rendererTransferCoordinator.beginClose()
        let openingDriver = openingTechnicalSessionDriver
        openingTechnicalSessionDriver = nil
        openingDriver?.hush()
        let previousClosingTask = closingTask
        let audioSessionLifecycle = audioSessionLifecycle
        let closeStartedAt = ContinuousClock.now
        let closeGeneration = generation
        let settlement = CloseSettlement()
        Task { @MainActor [weak self] in
            PlaybackTrace.event(
                "runtime.close.begin previous=\(previousClosingTask != nil)"
                    + " renderer=\(rendererCloseTask != nil)"
                    + " driver=\(openingDriver != nil)"
                    + " hadActiveDriver=\(hadActiveDriver)"
            )
            await previousClosingTask?.value
            PlaybackTrace.event("runtime.close.previousSettled")
            await rendererCloseTask?.value
            PlaybackTrace.event("runtime.close.rendererSettled")
            await openingDriver?.close(clearSource: hadActiveDriver == false)
            PlaybackTrace.event("runtime.close.driverSettled")
            if self?.generation == closeGeneration {
                await audioSessionLifecycle.deactivate()
            }
            if settlement.isSettled {
                PlaybackTrace.event(
                    "runtime.close.lateSettled elapsed="
                        + "\(PlaybackCloseBudget.milliseconds(ContinuousClock.now - closeStartedAt))"
                )
            } else {
                sourceAccess?.release()
                for subtitleAccess in externalSubtitleAccesses {
                    subtitleAccess.release()
                }
                for handle in externalSubtitleHandles { handle.release() }
            }
            PlaybackTrace.event("runtime.close.end")
            settlement.settle(.closed)
        }
        let deadlineTask = Task { @MainActor in
            try? await Task.sleep(for: PlaybackCloseBudget.deadline)
            guard Task.isCancelled == false else { return }
            settlement.settle(.overran)
        }
        let closeTask = Task { @MainActor [weak self] in
            let outcome = await settlement.wait()
            deadlineTask.cancel()
            guard let self else { return }
            switch outcome {
            case .closed:
                finishClose(settlement)
            case .overran:
                forceTeardown(
                    settlement: settlement,
                    reason: leaveReason,
                    elapsed: ContinuousClock.now - closeStartedAt,
                    openingDriver: openingDriver,
                    sourceAccess: sourceAccess,
                    externalSubtitleAccesses: externalSubtitleAccesses,
                    externalSubtitleHandles: externalSubtitleHandles
                )
            }
        }
        closingTask = closeTask
        closingSettlement = settlement
        clearPresentation()
        logger.info("session stopped")
        return closeTask
    }

    private func finishClose(_ settlement: CloseSettlement) {
        guard closingSettlement === settlement else { return }
        closingSettlement = nil
        settleCloseResidency()
    }

    private func settleCloseResidency() {
        guard case .closing = residency else { return }
        residency = .browsing
    }

    private func forceTeardown(
        settlement: CloseSettlement,
        reason: PlaybackLeaveReason?,
        elapsed: Duration,
        openingDriver: PlaybackMediaSessionDriver?,
        sourceAccess: MediaAccessLease?,
        externalSubtitleAccesses: [MediaAccessLease],
        externalSubtitleHandles: [MediaByteStreamHandle]
    ) {
        let elapsedMilliseconds = PlaybackCloseBudget.milliseconds(elapsed)
        let reasonDescription = reason?.rawValue ?? "requestReplacement"
        let abandonedDrivers = rendererTransferCoordinator.abandonClose()
        openingDriver?.abandon()
        audioSessionLifecycle.abandonDeactivation()
        sourceAccess?.release()
        for subtitleAccess in externalSubtitleAccesses {
            subtitleAccess.release()
        }
        for handle in externalSubtitleHandles { handle.release() }
        PlaybackTrace.event(
            "runtime.close.overran elapsed=\(elapsedMilliseconds)"
                + " reason=\(reasonDescription)"
                + " abandonedDrivers=\(abandonedDrivers)"
        )
        SurfaceInputProbes.record(
            "closeOverran reason=\(reasonDescription)"
                + " elapsedMs=\(elapsedMilliseconds)",
            retention: .evidence
        )
        guard closingSettlement === settlement else { return }
        closingTask = nil
        closingSettlement = nil
        settleCloseResidency()
    }

    private func clearPresentation() {
        presentationState = .hidden
        cancelSeekIndication()
        updateLoadingState { $0.clear() }
        videoRendererIsPublished = false
        rendererTransferCoordinator.invalidatePresentationState()
        publishRendererTransferObservation()
        activeTechnicalSessionID = nil
        updateActiveSessionID(nil)
        currentLaunchRequest = nil
        prefetchedMetadata = nil
        resetSlowDiagnosticsState()
        availableAudioTracks = []
        currentAudioTrackID = nil
        availableSubtitleTracks = []
        currentSubtitleTrackID = nil
        activeSubtitleCues = []
        activeSubtitleFrame = nil
        mediaKind = .video
        audioSpectrumFrame = .silent
        playbackPosition = .init(seconds: 0, duration: 0)
        selectedProjectionType = .flat
        selectedHorizontalFieldOfViewDegrees = nil
        selectedStereoLayout = .mono
        usesDolbyVisionFallback = false
        sourceVideoContentKind = .rectilinear
        sourceStereoLayout = .mono
        sourceMediaFormatIsCaptured = false
        usesSourceFormat = true
        mediaFormatIsKnown = false
        effectiveVideoFormatRevision = nil
        technicalSessionFormatReplacementIsPending = false
        technicalSessionMediaFormatInterpretation = nil
        activeSourceReadFailureSequence = 0
        clearVideoComponentBindingObservation()
        lastResolvedProfile = nil
    }

    private func updateActiveSessionID(_ newSessionID: String?) {
        let previousSessionID = activeSessionID
        guard previousSessionID != newSessionID else { return }
        activeSessionID = newSessionID
        discardSurfaceTransportIntent()

        switch (previousSessionID, newSessionID) {
        case (nil, let currentID?):
            sessionLifecycleHandler?(.activated(id: currentID))
        case (let previousID?, let currentID?):
            sessionLifecycleHandler?(
                .replaced(
                    previousID: previousID,
                    currentID: currentID
                )
            )
        case (let previousID?, nil):
            sessionLifecycleHandler?(.ended(id: previousID))
        case (nil, nil):
            break
        }
    }

    public static let presentationSettlementDeadline = Duration.seconds(30)

    public func waitUntilPresentationSettled(
        to presentation: PlaybackPresentation,
        allowsPendingSessionStart: Bool = false,
        deadline: Duration = PlaybackRuntime.presentationSettlementDeadline,
        clock: ContinuousClock = ContinuousClock()
    ) async -> Bool {
        #if DEBUG
        if debugConsumePresentationSettlementFault() == .timeout {
            SurfaceInputProbes.record(
                "presentationSettlement fault=settlement-timeout"
                    + " target=\(presentation.rawValue)",
                retention: .evidence
            )
            return false
        }
        #endif
        if let cutover = currentCutoverSnapshot() {
            do {
                try await reconcileAndDeliverTechnicalSessionReplacementIfNeeded(
                    cutover: cutover
                )
            } catch {
                fail(error)
                return false
            }
        }
        if presentationIsSettled(presentation) {
            if let cutover = currentCutoverSnapshot() {
                completeTechnicalSessionReplacementAfterSettlement(
                    cutover: cutover
                )
            }
            return true
        }
        let startedAt = clock.now
        while true {
            guard Task.isCancelled == false else { return false }
            guard productLifecycle != .failed else { return false }
            if productLifecycle == .ended {
                guard currentCutoverSnapshot() != nil else {
                    return false
                }
            }
            let sessionIsAvailable = hasActivePlaybackRequest
                && activeSessionID != nil
                && activeTechnicalSessionID != nil
            guard sessionIsAvailable || allowsPendingSessionStart else {
                return false
            }
            guard clock.now - startedAt < deadline else { return false }
            do {
                try await Task.sleep(for: .milliseconds(25))
            } catch {
                return false
            }
            if let cutover = currentCutoverSnapshot() {
                do {
                    try await reconcileAndDeliverTechnicalSessionReplacementIfNeeded(
                        cutover: cutover
                    )
                } catch {
                    fail(error)
                    return false
                }
            }
            if presentationIsSettled(presentation) {
                if let cutover = currentCutoverSnapshot() {
                    completeTechnicalSessionReplacementAfterSettlement(
                        cutover: cutover
                    )
                }
                return true
            }
        }
    }

    /// The presentation facts of the active session. A PlaybackCore session keeps
    /// them in the session's debug state; an externally driven session has no
    /// session, so the coordinator keeps them itself.
    private var activePresentationStateRecord: PresentationStateRecord? {
        rendererTransferCoordinator.debugSnapshot()?.presentationState
            ?? rendererTransferCoordinator.externallyDrivenPresentationState
    }

    private func presentationIsSettled(_ presentation: PlaybackPresentation) -> Bool {
        guard activeSessionID != nil,
              attachedPresentation == presentation,
              let record = activePresentationStateRecord,
              let streamEpoch = reportedStreamEpoch,
              rendererPixelVideoComponentRevision == videoComponentRevision,
              rendererPixelStreamEpoch == streamEpoch else {
            return false
        }
        return Self.presentationTransitionCanCommit(
            record: record,
            presentation: presentation,
            activeTechnicalSessionID: activeTechnicalSessionID,
            lifecycle: productLifecycle
        )
    }

    static func presentationTransitionCanCommit(
        record: PresentationStateRecord,
        presentation: PlaybackPresentation,
        activeTechnicalSessionID: String?,
        lifecycle: ProductPlaybackLifecycle
    ) -> Bool {
        guard record.mediaSessionID == activeTechnicalSessionID,
              record.requestedMode == presentation.rawValue,
              record.displayedPixelBuffer == true,
              lifecycle != .failed,
              let phase = PlaybackPresentationSettlementPhase(rawValue: record.phase) else {
            return false
        }
        switch phase {
        case .settled:
            return true
        case .surfaceAttached:
            return false
        }
    }

    @discardableResult
    func recordPresentationState(
        presentation: PlaybackPresentation,
        phase: PlaybackPresentationSettlementPhase,
        entityID: String,
        technicalSessionID: String?,
        videoComponentRevision: UInt64,
        streamEpoch: UInt64?,
        realityViewID: String,
        entityParentID: String? = nil,
        desiredImmersiveViewingMode: String? = nil,
        actualImmersiveViewingMode: String? = nil,
        desiredViewingMode: String? = nil,
        actualViewingMode: String? = nil,
        desiredSpatialVideoMode: String? = nil,
        actualSpatialVideoMode: String? = nil,
        componentRenderingStatus: String? = nil,
        displayedPixelBuffer: Bool? = nil
    ) -> Bool {
        guard activeSessionID != nil,
              let mediaSessionID = rendererTransferCoordinator.activeDriverSessionID else { return false }
        let record = PresentationStateRecord(
            mediaSessionID: mediaSessionID,
            requestedMode: presentation.rawValue,
            phase: phase.rawValue,
            platform: platformName,
            sceneContainer: .init(known: presentation.sceneContainer),
            realityViewIdentity: .init(known: realityViewID),
            entityParentIdentity: Self.observedFact(entityParentID),
            desiredImmersiveViewingMode: Self.observedFact(desiredImmersiveViewingMode),
            actualImmersiveViewingMode: Self.observedFact(actualImmersiveViewingMode),
            desiredViewingMode: Self.observedFact(desiredViewingMode),
            actualViewingMode: Self.observedFact(actualViewingMode),
            desiredSpatialVideoMode: Self.observedFact(desiredSpatialVideoMode),
            actualSpatialVideoMode: Self.observedFact(actualSpatialVideoMode),
            componentRenderingStatus: componentRenderingStatus.map { .init(known: $0) },
            displayedPixelBuffer: displayedPixelBuffer,
            audioSessionActive: audioSessionLifecycle.isActive,
            transitionResult: .init(known: "succeeded")
        )
        let outputIsPresentable = phase == .settled && displayedPixelBuffer == true
        let reportedPixelIdentity = PlaybackPresentationSurfacePixelIdentity(
            technicalSessionID: technicalSessionID,
            videoComponentRevision: videoComponentRevision,
            streamEpoch: streamEpoch
        )
        let currentPixelIdentity = PlaybackPresentationSurfacePixelIdentity(
            technicalSessionID: activeTechnicalSessionID,
            videoComponentRevision: self.videoComponentRevision,
            streamEpoch: reportedStreamEpoch
        )
        let pixelIdentityIsCurrent = boundVideoComponentRevision
            == reportedPixelIdentity.videoComponentRevision
            && Self.presentationSurfacePixelIdentityIsCurrent(
                record: record,
                presentation: presentation,
                reported: reportedPixelIdentity,
                current: currentPixelIdentity,
                lifecycle: productLifecycle
            )
        if displayedPixelBuffer == true,
           rendererConsumerEntityID == entityID,
           pixelIdentityIsCurrent {
            rendererPixelVideoComponentRevision = videoComponentRevision
            rendererPixelStreamEpoch = streamEpoch
        }
        if outputIsPresentable {
            if presentationState != .videoVisible {
                presentationState = .videoVisible
                markActivePresentationUsable()
            }
        }
        if activePresentationStateRecord != record {
            rendererTransferCoordinator.recordPresentationState(record)
        }
        return attachedPresentation == presentation
            && rendererConsumerEntityID == entityID
            && outputIsPresentable
            && pixelIdentityIsCurrent
    }

    static func presentationSurfacePixelIdentityIsCurrent(
        record: PresentationStateRecord,
        presentation: PlaybackPresentation,
        reported: PlaybackPresentationSurfacePixelIdentity,
        current: PlaybackPresentationSurfacePixelIdentity,
        lifecycle: ProductPlaybackLifecycle
    ) -> Bool {
        guard reported == current,
              reported.technicalSessionID != nil,
              reported.streamEpoch != nil,
              record.mediaSessionID == reported.technicalSessionID else {
            return false
        }
        return presentationTransitionCanCommit(
            record: record,
            presentation: presentation,
            activeTechnicalSessionID: current.technicalSessionID,
            lifecycle: lifecycle
        )
    }

    private func clearVideoComponentBindingObservation(
        for entityID: String? = nil
    ) {
        if let entityID,
           rendererConsumerEntityID != entityID {
            return
        }
        boundVideoComponentRevision = nil
        rendererPixelVideoComponentRevision = nil
        rendererPixelStreamEpoch = nil
    }

    private func currentCutoverSnapshot()
        -> RendererTransferCoordinator.CutoverSnapshot? {
        rendererTransferCoordinator.cutoverSnapshot(
            generation: generation,
            logicalSessionID: activeSessionID,
            activeTechnicalSessionID: activeTechnicalSessionID
        )
    }

    private func cutoverIsCurrent(
        _ cutover: RendererTransferCoordinator.CutoverSnapshot
    ) -> Bool {
        rendererTransferCoordinator.cutoverIsCurrent(
            cutover.token,
            generation: generation,
            logicalSessionID: activeSessionID,
            activeTechnicalSessionID: activeTechnicalSessionID
        )
    }

    private func observeEndedContinuityIfAvailable(
        for cutover: RendererTransferCoordinator.CutoverSnapshot
    ) {
        guard cutoverIsCurrent(cutover),
              let continuity = rendererTransferCoordinator
                .observeEndedContinuity(for: cutover.token) else { return }
        adoptEndedContinuity(continuity, cutover: cutover)
    }

    private func adoptEndedContinuity(
        _ continuity: PlaybackEndedContinuity,
        cutover: RendererTransferCoordinator.CutoverSnapshot
    ) {
        guard cutoverIsCurrent(cutover) else { return }
        invalidatePendingDisplayedImageClear()
        endedRecoveryInFlight = false
        lifecycle = .ended(PlaybackEndReceipt(restoring: continuity))
        didEndNaturally = continuity.reason == .naturalCompletion
        playbackPosition = .init(
            seconds: continuity.logicalPosition.seconds,
            duration: max(
                playbackPosition.duration,
                continuity.logicalPosition.seconds
            )
        )
        telemetryState.setCurrentSeconds(continuity.logicalPosition.seconds)
        let endedSessionID = activeSessionID
        Task { @MainActor [weak self] in
            guard let self,
                  activeSessionID == endedSessionID else { return }
            await audioSessionLifecycle.deactivate()
            guard activeSessionID == endedSessionID else { return }
            recordAudioSessionFact()
        }
        if rendererTransferCoordinator.recordNaturalEndNotification(
            for: cutover.token,
            continuity: continuity
        ) {
            notifyNaturalPlaybackEnd()
        }
    }

    private func receiveReplacementStatus(_ status: PlaybackStatus) -> Bool {
        guard let cutover = currentCutoverSnapshot() else { return false }
        if case .failed = status { return false }
        observeEndedContinuityIfAvailable(for: cutover)
        guard let currentCutover = currentCutoverSnapshot(),
              case .ended = currentCutover.delivery.continuity else {
            return false
        }
        return true
    }

    private func reconcileAndDeliverTechnicalSessionReplacementIfNeeded(
        cutover: RendererTransferCoordinator.CutoverSnapshot
    ) async throws {
        observeEndedContinuityIfAvailable(for: cutover)
        guard let snapshot = currentCutoverSnapshot(),
              snapshot.token == cutover.token else {
            throw RuntimeError.mediaSessionChanged
        }
        guard case .pending = snapshot.delivery else { return }
        rendererPixelVideoComponentRevision = nil
        rendererPixelStreamEpoch = nil
        do {
            try await rendererTransferCoordinator.restartPendingDelivery(
                for: cutover.token
            )
        } catch let error as RendererTransferCoordinator.TransferError {
            throw runtimeError(for: error)
        }
        observeEndedContinuityIfAvailable(for: cutover)
    }

    private func completeTechnicalSessionReplacementAfterSettlement(
        cutover: RendererTransferCoordinator.CutoverSnapshot
    ) {
        guard cutoverIsCurrent(cutover),
              rendererTransferCoordinator.completeCutover(cutover.token) else { return }
        technicalSessionReplacementStage = .completed
    }

    private func replacementRendererTargetIsCurrent(
        for presentation: PlaybackPresentation
    ) -> Bool {
        guard attachedPresentation == presentation,
              attachment?.presentation == presentation,
              let entityID = attachment?.entityID else { return false }
        return rendererTransferCoordinator.rendererTargetIsCurrent(
            presentation: presentation,
            entityID: entityID,
            videoComponentRevision: videoComponentRevision
        )
    }

    private func publishRendererTransferObservation() {
        let snapshot = rendererTransferCoordinator.consumerSnapshot
        rendererConsumerPresentation = snapshot.presentation
        rendererConsumerEntityID = snapshot.entityID
        boundVideoComponentRevision = snapshot.boundVideoComponentRevision
    }

    private func runtimeError(
        for error: RendererTransferCoordinator.TransferError
    ) -> RuntimeError {
        switch error {
        case .noActiveRenderer:
            .noSession
        case .transferPending:
            .rendererTransferPending
        case .staleTransfer:
            .mediaSessionChanged
        }
    }

    public func outputObservation() -> PlaybackOutputObservation {
        let publishedSnapshot = rendererTransferCoordinator.debugSnapshot()
        let snapshot = activeSessionID == nil ? nil : publishedSnapshot
        let sourceReadObservation = openingTechnicalSessionDriver?.debugSnapshot()?
            .sourceReadObservation
            ?? rendererTransferCoordinator.preparedDebugSnapshot()?
                .sourceReadObservation
            ?? publishedSnapshot?.sourceReadObservation
        let presentation = snapshot?.presentationState
        let audioSession = audioSessionLifecycle.observation
        return PlaybackOutputObservation(
            capturedAt: snapshot?.generatedAt ?? Date(),
            mediaSessionID: snapshot?.mediaSession?.mediaSessionID,
            streamEpoch: snapshot?.streamEpoch ?? 0,
            lifecycle: productLifecycle,
            positionSeconds: snapshot?.rendererState?.currentTimeSeconds
                ?? playbackPosition.seconds,
            videoSampleCount: snapshot?.sampleCount ?? 0,
            acceptedRendererInputCount: snapshot?.acceptedRendererInputCount ?? 0,
            decoderBootstrapComplete: snapshot?.decoderBootstrap?.complete ?? false,
            requestedPlaybackRate: snapshot?.rendererState?.rate
                ?? snapshot?.decoderBootstrap?.targetRate
                ?? snapshot?.mediaSession?.initialRate
                ?? 0,
            actualTimebaseRate: snapshot?.rendererState?.actualTimebaseRate ?? 0,
            realityKitRendererBound: snapshot?.realityKitBinding?.active == true
                && snapshot?.realityKitBinding?.componentAttached == true,
            videoComponentReady: presentation?.componentRenderingStatus?.value?
                .localizedCaseInsensitiveContains("ready") == true,
            displayedPixelBuffer: presentation?.displayedPixelBuffer
                ?? snapshot?.rendererState?.displayedPixelBuffer
                ?? false,
            desiredImmersiveViewingMode: presentation?.desiredImmersiveViewingMode.value,
            actualImmersiveViewingMode: presentation?.actualImmersiveViewingMode.value,
            desiredViewingMode: presentation?.desiredViewingMode.value,
            actualViewingMode: presentation?.actualViewingMode.value,
            desiredSpatialVideoMode: presentation?.desiredSpatialVideoMode.value,
            actualSpatialVideoMode: presentation?.actualSpatialVideoMode.value,
            hasAudio: availableAudioTracks.isEmpty == false,
            audioSampleBufferCount: snapshot?.audioSampleBufferCount ?? 0,
            audioRendererSampleBufferCount: snapshot?.audioRendererState?
                .enqueuedSampleBufferCount ?? 0,
            audioRendererStreamEpoch: snapshot?.audioRendererState?.streamEpoch ?? 0,
            audioRendererStatus: snapshot?.audioRendererState?.status ?? "unknown",
            audioRendererVolume: snapshot?.audioRendererState?.volume ?? 1,
            audioRendererMuted: snapshot?.audioRendererState?.muted ?? false,
            audioRendererError: snapshot?.audioRendererState?.error,
            audioSessionActive: audioSessionLifecycle.isActive,
            audioSessionCategory: audioSession.category,
            audioSessionMode: audioSession.mode,
            audioSessionOutputPortTypes: audioSession.outputPortTypes,
            systemOutputVolume: audioSession.outputVolume,
            sourceReadBytesPerSecond: sourceReadObservation?.bytesPerSecond ?? 0,
            sourceReadPendingSeconds: sourceReadObservation?.pendingReadSeconds ?? 0,
            loadingVisibility: loadingState.visibility,
            loadingStage: loadingState.stage,
            loadingCausalEvidence: loadingState.causalEvidence
        )
    }

    public func debugSnapshot() -> PlaybackDebugSnapshotV1? {
        guard activeSessionID != nil else { return nil }
        return rendererTransferCoordinator.debugSnapshot()
    }

    /// The stream epoch a presentation surface reports for the pixels it sees. A
    /// PlaybackCore session takes it from its driver; an externally driven session
    /// has none, so the epoch of the renderer graph the runtime installed stands
    /// in, and it changes exactly when that graph does.
    public var reportedStreamEpoch: UInt64? {
        if externalVideoSessionID != nil {
            return UInt64(rendererTransferCoordinator.consumerSnapshot.rendererEpoch)
        }
        return debugSnapshot()?.streamEpoch
    }

    #if DEBUG
    public func debugEvidenceJSON() -> String {
        rendererTransferCoordinator.debugEvidenceJSON()
            ?? openingTechnicalSessionDriver?.debugEvidenceJSON()
            ?? ""
    }
    #endif

    func activeSessionForVerification() -> SampleBufferPlaybackSession? {
        guard activeSessionID != nil else { return nil }
        return rendererTransferCoordinator.sessionForVerification()
    }

    private var platformName: String {
        "visionOS"
    }

    private static func observedFact(_ value: String?) -> ObservedStringFact {
        value.map { .init(known: $0) } ?? .init(.notExposed)
    }

    private static func subtitleTrack(
        _ track: PlaybackSubtitleTrack
    ) -> PlaybackModel.SubtitleTrack {
        PlaybackModel.SubtitleTrack(
            id: track.id,
            languageCode: track.language,
            displayName: track.label,
            codecName: track.codecName,
            isExternal: track.id.hasPrefix("external.subtitle.")
        )
    }

    private func frameStep(direction: Double) {
        pendingFrameStepDelta += direction > 0 ? 1 : -1
        let frameSeconds = diagnostics.nominalFrameRate > 0
            ? 1 / diagnostics.nominalFrameRate
            : 1.0 / 30
        holdPosition(
            at: (heldPositionSeconds ?? playbackPosition.seconds) + direction * frameSeconds
        )
        if direction < 0 {
            beginEndedRecoveryIfNeeded(targetBoundary: .beforeEnd)
        }
        guard frameStepTask == nil else { return }
        updateLoadingState { $0.clearTransientLoading() }
        resetActualPlaybackSampling()
        invalidatePendingDisplayedImageClear()
        let playbackObservationGeneration = observationGeneration
        frameStepGeneration &+= 1
        let generation = frameStepGeneration
        frameStepTask = Task { [weak self] in
            defer { self?.finishFrameStepping(generation: generation) }
            guard let self else { return }
            while self.frameStepGeneration == generation, self.pendingFrameStepDelta != 0 {
                let delta = self.pendingFrameStepDelta
                self.pendingFrameStepDelta = 0
                do {
                    let landing = try await self.rendererTransferCoordinator.stepFrames(
                        by: delta
                    )
                    self.emitPlaybackObservation(
                        .seekCompleted(positionSeconds: landing.seconds),
                        generation: playbackObservationGeneration
                    )
                } catch let error as RendererTransferCoordinator.TransferError {
                    self.fail(self.runtimeError(for: error))
                    return
                } catch let error as PlaybackControlError {
                    if case .seekSuperseded = error { return }
                    self.fail(error)
                    return
                } catch {
                    self.fail(error)
                    return
                }
            }
        }
        beginFrameStepIndication(generation: generation)
    }

    private func finishFrameStepping(generation: UInt64) {
        guard frameStepGeneration == generation else { return }
        frameStepTask = nil
        pendingFrameStepDelta = 0
        endFrameStepIndication()
        releasePositionHoldIfIdle()
    }

    private func resetFrameStepping() {
        frameStepGeneration &+= 1
        frameStepTask?.cancel()
        frameStepTask = nil
        pendingFrameStepDelta = 0
        heldPositionSeconds = nil
        cancelSeekIndication()
    }

    private func holdPosition(at seconds: Double) {
        let duration = playbackPosition.duration
        let clamped = duration > 0 ? min(duration, max(0, seconds)) : max(0, seconds)
        heldPositionSeconds = clamped
        playbackPosition = .init(seconds: clamped, duration: duration)
    }

    private func releasePositionHoldIfIdle() {
        guard heldPositionSeconds != nil, !seekIsInProgress, frameStepTask == nil else { return }
        heldPositionSeconds = nil
        playbackPosition = .init(
            seconds: diagnostics.currentSeconds,
            duration: playbackPosition.duration
        )
    }

    private func beginEndedRecoveryIfNeeded(
        targetBoundary: PlaybackSeekTargetBoundary
    ) {
        guard targetBoundary == .beforeEnd,
              case .ended = lifecycle,
              endedRecoveryInFlight == false else { return }
        endedRecoveryInFlight = true
        emitPlaybackObservation(.lifecycle(productLifecycle))
        SurfaceInputProbes.record(
            "endedRecovery began targetSeconds=\(playbackPosition.seconds)",
            retention: .evidence
        )
    }

    private func beginRecoveryIndication() {
        guard let activeTechnicalSessionID else { return }
        updateLoadingState { stateMachine in
            stateMachine.beginRecovery(
                technicalSessionID: activeTechnicalSessionID,
                runtimeGeneration: observationGeneration
            )
        }
    }

    private func endRecoveryIndication() {
        guard let activeTechnicalSessionID else { return }
        updateLoadingState { stateMachine in
            stateMachine.endRecovery(
                technicalSessionID: activeTechnicalSessionID,
                runtimeGeneration: observationGeneration
            )
        }
    }

    private func beginAudioTrackSwitchIndication(
        targetSeconds: Double,
        token: UInt64
    ) {
        switch productLifecycle {
        case .ready, .playing, .paused:
            break
        case .idle, .loading, .ended, .failed:
            return
        }
        guard let activeTechnicalSessionID else { return }
        audioTrackSwitchRebuildToken = token
        audioTrackSwitchRebuildStartedAtMillis =
            DispatchTime.now().uptimeNanoseconds / 1_000_000
        updateLoadingState { stateMachine in
            stateMachine.beginAudioTrackSwitch(
                fromTrackID: currentAudioTrackID,
                targetSeconds: targetSeconds,
                technicalSessionID: activeTechnicalSessionID,
                runtimeGeneration: observationGeneration
            )
        }
        audioTrackSwitchRebuildTimeoutTask?.cancel()
        audioTrackSwitchRebuildTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard Task.isCancelled == false, let self else { return }
            guard self.audioTrackSwitchRebuildToken == token else { return }
            self.endAudioTrackSwitchIndication(token: token)
            SurfaceInputProbes.record(
                "audioTrackSwitch loading timedOut token=\(token)",
                retention: .evidence
            )
        }
        SurfaceInputProbes.record(
            "audioTrackSwitch loading began"
                + " from=\(currentAudioTrackID ?? "none")"
                + " targetSeconds=\(targetSeconds) token=\(token)",
            retention: .evidence
        )
    }

    private func endAudioTrackSwitchIndication(token: UInt64) {
        guard token == audioTrackSwitchRebuildToken else { return }
        audioTrackSwitchRebuildToken = 0
        audioTrackSwitchRebuildTimeoutTask?.cancel()
        audioTrackSwitchRebuildTimeoutTask = nil
        let startedAt = audioTrackSwitchRebuildStartedAtMillis
        audioTrackSwitchRebuildStartedAtMillis = nil
        let elapsedMillis = startedAt.map {
            (DispatchTime.now().uptimeNanoseconds / 1_000_000) - $0
        } ?? 0
        guard let activeTechnicalSessionID else {
            updateLoadingState { $0.clearStage() }
            return
        }
        updateLoadingState { stateMachine in
            stateMachine.endAudioTrackSwitch(
                technicalSessionID: activeTechnicalSessionID,
                runtimeGeneration: observationGeneration
            )
        }
        SurfaceInputProbes.record(
            "audioTrackSwitch loading ended elapsedMs=\(elapsedMillis) token=\(token)",
            retention: .evidence
        )
    }

    private func beginSeekIndication(targetSeconds: Double, seekGeneration: UInt64) {
        seekIndicationTask?.cancel()
        let delay = seekIndicationDelay
        seekIndicationTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard Task.isCancelled == false, let self else { return }
            guard seekIntentGeneration == seekGeneration,
                  seekIsInProgress,
                  let activeTechnicalSessionID else { return }
            updateLoadingState { stateMachine in
                stateMachine.beginSeek(
                    targetSeconds: targetSeconds,
                    technicalSessionID: activeTechnicalSessionID,
                    runtimeGeneration: observationGeneration
                )
            }
        }
    }

    private func endSeekIndication(seekGeneration: UInt64) {
        guard seekIntentGeneration == seekGeneration else { return }
        cancelSeekIndication()
        guard let activeTechnicalSessionID else { return }
        updateLoadingState { stateMachine in
            stateMachine.endSeek(
                technicalSessionID: activeTechnicalSessionID,
                runtimeGeneration: observationGeneration
            )
        }
    }

    private func beginFrameStepIndication(generation: UInt64) {
        seekIndicationTask?.cancel()
        let delay = seekIndicationDelay
        seekIndicationTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard Task.isCancelled == false, let self else { return }
            guard self.frameStepGeneration == generation,
                  self.frameStepTask != nil,
                  let activeTechnicalSessionID else { return }
            self.updateLoadingState { stateMachine in
                stateMachine.beginSeek(
                    targetSeconds: self.heldPositionSeconds
                        ?? self.playbackPosition.seconds,
                    technicalSessionID: activeTechnicalSessionID,
                    runtimeGeneration: self.observationGeneration
                )
            }
        }
    }

    private func endFrameStepIndication() {
        cancelSeekIndication()
        guard seekIsInProgress == false,
              let activeTechnicalSessionID else { return }
        updateLoadingState { stateMachine in
            stateMachine.endSeek(
                technicalSessionID: activeTechnicalSessionID,
                runtimeGeneration: observationGeneration
            )
        }
    }

    private func cancelSeekIndication() {
        seekIndicationTask?.cancel()
        seekIndicationTask = nil
    }

    private func updateLoadingState(
        _ update: (inout PlaybackLoadingStateMachine) -> Void
    ) {
        let previousStage = loadingStateMachine.state.stage
        update(&loadingStateMachine)
        loadingState = loadingStateMachine.state
        if loadingState.stage != previousStage {
            SurfaceInputProbes.record(
                "loadingStage \(previousStage?.rawValue ?? "none")"
                    + " -> \(loadingState.stage?.rawValue ?? "none")"
                    + " lifecycle=\(lifecycle.label)",
                retention: .evidence
            )
        }
    }

    private func beginOpeningForActiveTechnicalSession() {
        guard let request = currentLaunchRequest,
              let activeTechnicalSessionID else { return }
        updateLoadingState { stateMachine in
            stateMachine.beginOpening(
                runtimeGeneration: observationGeneration,
                requestID: String(describing: request.id),
                technicalSessionID: activeTechnicalSessionID
            )
        }
    }

    private func markActivePresentationUsable() {
        guard let activeTechnicalSessionID else { return }
        updateLoadingState { stateMachine in
            stateMachine.presentationBecameUsable(
                technicalSessionID: activeTechnicalSessionID,
                runtimeGeneration: observationGeneration
            )
        }
    }

    private func receive(
        _ observation: PlaybackDeliveryContinuityObservation,
        from driver: PlaybackMediaSessionDriver
    ) {
        guard rendererTransferCoordinator.isActive(driver),
              let activeTechnicalSessionID,
              driver.sessionID == activeTechnicalSessionID else { return }
        updateLoadingState { stateMachine in
            stateMachine.receive(
                observation,
                technicalSessionID: activeTechnicalSessionID,
                runtimeGeneration: observationGeneration,
                lifecycle: productLifecycle
            )
        }
    }

    private func receive(
        _ status: PlaybackStatus,
        from driver: PlaybackMediaSessionDriver
    ) {
        guard openingTechnicalSessionDriver === driver
                || rendererTransferCoordinator.isActive(driver) else { return }
        endedRecoveryInFlight = false
        if receiveReplacementStatus(status) { return }
        let previousLifecycle = lifecycle
        lifecycle = status
        emitPlaybackObservation(.lifecycle(productLifecycle))
        switch status {
        case .idle:
            if audioTrackSwitchRebuildToken != 0 {
                audioTrackSwitchRebuildToken = 0
                audioTrackSwitchRebuildTimeoutTask?.cancel()
                audioTrackSwitchRebuildTimeoutTask = nil
                updateLoadingState { $0.clearStage() }
            }
        case .loading:
            break
        case .ready, .playing:
            didEndNaturally = false
        case .paused:
            didEndNaturally = false
            updateLoadingState { $0.clearTransientLoading() }
        case .ended(let receipt):
            updateLoadingState { $0.clearStage() }
            didEndNaturally = receipt.reason == .naturalCompletion
            let endedSessionID = activeSessionID
            Task { @MainActor [weak self] in
                guard let self,
                      activeSessionID == endedSessionID else { return }
                await audioSessionLifecycle.deactivate()
                guard activeSessionID == endedSessionID else { return }
                recordAudioSessionFact()
            }
            displayedImageGeneration += 1
            let clearGeneration = displayedImageGeneration
            Task { [weak self] in
                guard let self, let endedSessionID else { return }
                await Task.yield()
                guard case .ended = lifecycle,
                      activeSessionID == endedSessionID,
                      displayedImageGeneration == clearGeneration,
                      surfaceSeekPreviewActive == false else { return }
                await rendererTransferCoordinator.clearDisplayedVideoImage(
                    forMediaSessionID: endedSessionID
                )
            }
            if receipt.reason == .naturalCompletion {
                notifyNaturalPlaybackEnd()
            }
        case .failed(let message):
            updateLoadingState { $0.clearStage() }
            let failedSessionID = activeSessionID
            Task { @MainActor [weak self] in
                guard let self,
                      activeSessionID == failedSessionID else { return }
                await audioSessionLifecycle.deactivate()
                guard activeSessionID == failedSessionID else { return }
                recordAudioSessionFact()
            }
            if unmetCapabilities.contains(where: \.preventsPlayback) {
                setUserVisibleIssue(.capabilityUnavailable(.videoDecoderUnavailable))
            } else {
                if let failure = activePlaybackFailure(
                    from: driver,
                    previousLifecycle: previousLifecycle
                ) {
                    setUserVisibleIssue(.activePlaybackFailure(failure))
                    emitPlaybackObservation(.activeFailure(failure))
                } else if userVisibleIssue?.interruptsPlayback != true {
                    setUserVisibleIssue(.playbackFailed)
                }
                if consumeResumeHealing() { return }
            }
            logger.error("playback failed message=\(message, privacy: .public)")
        }
    }

    private func activePlaybackFailure(
        from driver: PlaybackMediaSessionDriver,
        previousLifecycle: PlaybackStatus
    ) -> PlaybackActiveFailure? {
        switch previousLifecycle {
        case .ready, .playing, .paused:
            break
        case .idle, .loading, .ended, .failed:
            return nil
        }
        guard rendererTransferCoordinator.isActive(driver),
              driver.sessionID == activeTechnicalSessionID,
              let request = currentLaunchRequest,
              let mediaSessionID = activeSessionID else { return nil }
        if let operation = driver.debugSnapshot()?.lastCompletedOperation,
           operation.kind == .seek,
           operation.state == .failed {
            return nil
        }

        guard let coreContext = driver.activeFailureContext else { return nil }
        let sourceFailure: MediaSourceReadFailure?
        if case .sourceRead = coreContext {
            let sourceObservation = request.source.byteStreamHandle?.latestReadFailure()
            if let sourceObservation,
               sourceObservation.sequence > activeSourceReadFailureSequence {
                activeSourceReadFailureSequence = sourceObservation.sequence
                sourceFailure = sourceObservation.failure
            } else {
                sourceFailure = nil
            }
        } else {
            sourceFailure = nil
        }
        guard let cause = Self.activeFailureCause(
            sourceFailure: sourceFailure,
            coreContext: coreContext
        ) else { return nil }
        let causalSeconds = driver.currentTime()?.seconds
        let causalPosition = PlaybackModel.PlaybackPosition(
            seconds: causalSeconds?.isFinite == true
                ? max(0, causalSeconds ?? playbackPosition.seconds)
                : playbackPosition.seconds,
            duration: playbackPosition.duration
        )
        return PlaybackActiveFailure(
            cause: cause,
            causalPosition: causalPosition,
            runtimeGeneration: observationGeneration,
            requestID: request.id,
            mediaSessionID: mediaSessionID
        )
    }

    static func activeFailureCause(
        sourceFailure: MediaSourceReadFailure?,
        coreContext: PlaybackCoreActiveFailureContext?
    ) -> PlaybackActiveFailure.Cause? {
        PlaybackMediaSessionDriver.activeFailureCause(
            sourceFailure: sourceFailure,
            coreContext: coreContext
        )
    }

    static func capabilityFacts(from diagnostics: PlaybackDiagnostics) -> PlaybackCapabilityFacts {
        PlaybackMediaSessionDriver.capabilityFacts(from: diagnostics)
    }

    private func recordAudioSessionFact() {
        guard activeSessionID != nil else { return }
        rendererTransferCoordinator.updateAudioSessionActive(
            audioSessionLifecycle.isActive
        )
    }

    private func refreshDisplayCriteria() {
        if case .playing(let host) = residency,
           let facts = rendererTransferCoordinator.activeDisplayFacts {
            displayCriteria.update(
                frameRate: facts.frameRate,
                format: facts.format,
                host: host
            )
        } else {
            displayCriteria.clear()
        }
    }

    func receive(_ diagnostics: PlaybackDiagnostics) {
        refreshDisplayCriteria()
        recordActualPlayback(until: diagnostics.currentSeconds)
        telemetryState.update(diagnostics)
        if let cutover = currentCutoverSnapshot(),
           case .ended(let continuity) = cutover.delivery.continuity {
            telemetryState.setCurrentSeconds(continuity.logicalPosition.seconds)
            playbackPosition = .init(
                seconds: continuity.logicalPosition.seconds,
                duration: max(
                    diagnostics.durationSeconds,
                    continuity.logicalPosition.seconds
                )
            )
        } else {
            playbackPosition = .init(
                seconds: heldPositionSeconds ?? diagnostics.currentSeconds,
                duration: diagnostics.durationSeconds
            )
        }
        synchronizeSlowDiagnosticsState(from: diagnostics)
        emitPlaybackObservation(
            .diagnostics(
                position: playbackPosition,
                actualPlaybackSeconds: actualPlaybackSeconds
            )
        )
        guard let request = currentLaunchRequest,
              let profile = resolvedMediaProfile else { return }
        guard profile != lastResolvedProfile else { return }
        lastResolvedProfile = profile
        onMediaProfileResolved?(request, profile)
    }

    private func synchronizeSlowDiagnosticsState(from diagnostics: PlaybackDiagnostics) {
        let nextProfile = profile(from: diagnostics)
        if resolvedMediaProfile != nextProfile {
            resolvedMediaProfile = nextProfile
        }
        let nextUnmet = UnmetCapability.all(
            from: Self.capabilityFacts(from: diagnostics)
        )
        if resolvedUnmetCapabilities != nextUnmet {
            resolvedUnmetCapabilities = nextUnmet
        }
        let nextStalled = diagnostics.readinessState == "stalled"
        if isDiagnosticsStalled != nextStalled {
            isDiagnosticsStalled = nextStalled
        }
        resolvedVideoBitDepth = diagnostics.videoBitDepth
        refreshResolvedLightSpillGamma()
    }

    private func resetSlowDiagnosticsState() {
        if resolvedMediaProfile != nil {
            resolvedMediaProfile = nil
        }
        if resolvedUnmetCapabilities.isEmpty == false {
            resolvedUnmetCapabilities = []
        }
        if isDiagnosticsStalled {
            isDiagnosticsStalled = false
        }
        resolvedVideoBitDepth = 0
        observedDisplayedPixelFormat = nil
        refreshResolvedLightSpillGamma()
    }

    private func refreshResolvedLightSpillGamma() {
        let nextGamma = EnvironmentLightSpillGammaPolicy.resolve(
            hdrType: displayMediaProfile?.hdrType,
            videoBitDepth: resolvedVideoBitDepth,
            displayedPixelFormat: observedDisplayedPixelFormat
        )
        if resolvedLightSpillGamma != nextGamma {
            resolvedLightSpillGamma = nextGamma
        }
    }

    private func recordActualPlayback(until position: Double, at date: Date = Date()) {
        let nextActual = actualPlaybackAccumulator.record(
            positionSeconds: position,
            at: date,
            isPlaying: lifecycle == .playing,
            playbackRate: currentPlaybackSpeed.value
        )
        if actualPlaybackSeconds != nextActual {
            actualPlaybackSeconds = nextActual
        }
    }

    private func resetActualPlaybackSampling() {
        actualPlaybackAccumulator.markDiscontinuity()
    }

    private func emitPlaybackObservation(
        _ event: PlaybackRuntimeObservation.Event,
        generation: UInt64? = nil
    ) {
        onPlaybackObservation?(
            PlaybackRuntimeObservation(
                generation: generation ?? observationGeneration,
                event: event
            )
        )
    }

    private func invalidatePendingDisplayedImageClear() {
        displayedImageGeneration += 1
    }

    private func profile(from diagnostics: PlaybackDiagnostics) -> PlaybackModel.MediaProfile? {
        MediaFormatInterpreter.mediaProfile(
            projectionKind: diagnostics.projectionKind,
            viewPackingKind: diagnostics.viewPackingKind,
            isMVHEVC: diagnostics.isMVHEVC,
            dimensions: diagnostics.dimensions,
            encodedGeometry: diagnostics.videoGeometry.map {
                MediaFormatInterpreter.EncodedVideoGeometry(
                    width: $0.encodedDimensions.width,
                    height: $0.encodedDimensions.height,
                    horizontalSpacing: $0.sampleAspectRatio.horizontalSpacing,
                    verticalSpacing: $0.sampleAspectRatio.verticalSpacing
                )
            },
            transferFunction: diagnostics.transferFunction,
            dolbyVisionProfile: diagnostics.dolbyVisionProfile,
            formatHasDvcC: diagnostics.formatHasDvcC,
            formatHasDvvC: diagnostics.formatHasDvvC,
            dolbyVisionCrossCompatibilityID: diagnostics.dolbyVisionCrossCompatibilityID,
            dolbyVisionHasEnhancementLayer: diagnostics.dolbyVisionHasEnhancementLayer,
            codecName: diagnostics.codecName,
            nominalFrameRate: diagnostics.nominalFrameRate,
            durationSeconds: diagnostics.durationSeconds,
            fallback: prefetchedMetadata?.mediaProfile
        )
    }

    func fail(
        _ error: Error,
        issue: PlaybackUserVisibleIssue = .playbackControlFailed
    ) {
        if controlRejectionIsBenign(error) {
            SurfaceInputProbes.record(
                "controlRejected error=\(error.localizedDescription)"
                    + " lifecycle=\(lifecycle.label)",
                retention: .evidence
            )
            logger.notice(
                "runtime control rejected error=\(error.localizedDescription, privacy: .public)"
            )
            return
        }
        endedRecoveryInFlight = false
        updateLoadingState { $0.clearStage() }
        if controlRejectionIsBenign(error) == false {
            resumeHealingArmed = false
        }
        setUserVisibleIssue(issue)
        logger.error("runtime operation failed error=\(error.localizedDescription, privacy: .public)")
    }

    private func controlRejectionIsBenign(_ error: Error) -> Bool {
        if let error = error as? PlaybackControlError {
            switch error {
            case .operationInProgress, .timelineNotReady, .seekSuperseded,
                 .noActiveMediaSession, .mediaSessionClosed,
                 .openTerminatedByCleanup, .invalidSeekTime,
                 .invalidRate, .invalidVolume:
                return true
            default:
                return false
            }
        }
        if let error = error as? RuntimeError {
            switch error {
            case .noSession, .mediaSessionChanged, .rendererTransferPending,
                 .rendererConsumerBusy, .spatialPlaybackTransportUnavailable:
                return true
            case .rendererGraphPlaybackDidNotAdvance(let continuity):
                return continuity == .supersededByPause
            default:
                return false
            }
        }
        return false
    }

    public func setUserVisibleIssue(_ issue: PlaybackUserVisibleIssue?) {
        userVisibleIssue = issue
    }

    private func releaseSourceAccessIfUnowned(_ sourceAccess: MediaAccessLease?) {
        guard let sourceAccess,
              currentLaunchRequest?.sourceAccess !== sourceAccess else { return }
        sourceAccess.release()
    }

    static func parseResolution(_ dimensions: String) -> PlaybackModel.MediaProfile.Resolution? {
        MediaFormatInterpreter.parseResolution(dimensions)
    }

    private static func audioTrack(
        _ track: PlaybackAudioTrack,
        isDefault: Bool
    ) -> PlaybackModel.AudioTrack {
        PlaybackModel.AudioTrack(
            id: String(track.streamIndex),
            languageCode: track.language,
            displayName: track.label,
            isDefault: isDefault,
            codecName: track.codecName,
            channelCount: track.channelCount
        )
    }
}

private extension PlaybackDebugSnapshotV1 {
    var mediaFormatSignaling: MediaFormatInterpreter.SourceSignaling {
        MediaFormatInterpreter.SourceSignaling(
            providerProjectionKind: providerOpen?.formatSignaling.projectionKind.value,
            sampleProjectionKind: lastVideoSample?.formatSignaling.projectionKind.value,
            providerViewPackingKind: providerOpen?.formatSignaling.viewPackingKind.value,
            sampleViewPackingKind: lastVideoSample?.formatSignaling.viewPackingKind.value,
            isMVHEVC: providerOpen?.isMVHEVC == true
        )
    }
}

private extension PlaybackPresentation {
    var sceneContainer: String {
        switch self {
        case .window: "WindowGroup"
        case .portal: "WindowGroup.Portal"
        case .docked: "ImmersiveSpace.Docked"
        case .panorama: "ImmersiveSpace.Panorama"
        }
    }
}

private extension PlaybackAddress {
    var playbackCoreTransport: PlaybackSourceTransport {
        guard isRemote else { return .localFile }
        let preference: PlaybackDemuxBufferPreference = switch preferredBufferDepth {
        case .none:
            .none
        case .automatic:
            .automatic
        case .bytes(let byteLimit):
            .bytes(byteLimit)
        }
        return .remoteByteStream(buffering: preference)
    }
}
