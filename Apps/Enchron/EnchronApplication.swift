import Foundation
import DesignSystem
import GameStreaming
import MediaServer
import MediaLibrary
import MediaSource
import Observation
import OSLog
import Playback
import PlaybackCore
import SwiftUI
import UIKit

typealias StorageCredential = MediaSource.StorageCredential

enum EffectiveMediaFormatPresentationResolution: Equatable {
    case unchanged
    case present(PlaybackPresentation)
}

enum EffectiveMediaFormatPresentationResolver {
    static func resolve(
        _ interpretation: EffectiveMediaFormatInterpretation,
        from presentation: PlaybackPresentation
    ) -> EffectiveMediaFormatPresentationResolution {
        let family: PresentationContentFamily = interpretation.isPanoramic ? .panoramic : .flat
        guard presentation.contentFamily != family else {
            return .unchanged
        }
        return .present(family.mainWindowPresentation)
    }
}

enum EffectiveMediaFormatPresentationPlacement: Equatable {
    case placeDirectly(PresentationContentFamily)
    case transition(PlaybackPresentation)
}

enum EffectiveMediaFormatPresentationPlacementPolicy {
    static func placement(
        target: PlaybackPresentation,
        current: PlaybackPresentation,
        attachedPresentation: PlaybackPresentation?
    ) -> EffectiveMediaFormatPresentationPlacement {
        guard attachedPresentation == nil,
              current.usesMainWindow,
              target.usesMainWindow else {
            return .transition(target)
        }
        return .placeDirectly(target.contentFamily)
    }
}

@MainActor
final class ServerCertificateChangePlaybackBoundary {
    private let hasActivePlayback: () -> Bool
    private let isPlaybackPlaying: () -> Bool
    private let pausePlayback: () -> Void
    private let setUserVisibleIssue: (PlaybackUserVisibleIssue?) -> Void
    private let recordDiagnostic: (String) -> Void
    private var protectsCertificateChangeIssue = false

    init(
        hasActivePlayback: @escaping () -> Bool,
        isPlaybackPlaying: @escaping () -> Bool,
        pausePlayback: @escaping () -> Void,
        setUserVisibleIssue: @escaping (PlaybackUserVisibleIssue?) -> Void,
        recordDiagnostic: @escaping (String) -> Void
    ) {
        self.hasActivePlayback = hasActivePlayback
        self.isPlaybackPlaying = isPlaybackPlaying
        self.pausePlayback = pausePlayback
        self.setUserVisibleIssue = setUserVisibleIssue
        self.recordDiagnostic = recordDiagnostic
    }

    func receive(_ change: ServerCertificateChange) {
        protectsCertificateChangeIssue = hasActivePlayback()
        recordDiagnostic(
            "certificateBoundary changed previous=\(change.previousFingerprint)"
                + " new=\(change.currentFingerprint)"
        )
        if isPlaybackPlaying() {
            pausePlayback()
        }
        setUserVisibleIssue(.serverCertificateChanged)
    }

    func receive(_ observation: PlaybackRuntimeObservation) {
        switch observation.event {
        case .activeFailure where protectsCertificateChangeIssue:
            setUserVisibleIssue(.serverCertificateChanged)
        case .stopped:
            protectsCertificateChangeIssue = false
        case .diagnostics, .lifecycle, .activeFailure, .seekCompleted, .subtitleSelectionChanged:
            break
        }
    }
}

@MainActor
@Observable
final class EnchronApplication {
    private static let logger = Logger(subsystem: "app.enchron", category: "Application")
    let appModel: AppModel
    let playbackSessionModel: PlaybackSessionModel
    let playbackRuntime: PlaybackRuntime
    let playbackVideoEntityStore: PlaybackVideoEntityStore
    let mediaServerSources: MediaServerSources
    let embyNavigationModel: MediaServerNavigationModel
    let embySessionViewModel: MediaServerSessionViewModel
    let embyConnectionViewModel: MediaServerConnectionViewModel
    let embyHomeViewModel: MediaServerHomeViewModel
    let embySearchViewModel: MediaServerSearchViewModel
    let fileBrowsingViewModel: FileBrowsingViewModel
    let mediaLibraryViewModel: MediaLibraryViewModel
    let mediaLibraryUIState: MediaLibraryUIState
    let playbackLauncher: PlaybackLaunchCoordinator
    let settingsViewModel: SettingsViewModel
    let streamingModel: StreamingModel
    let modalPresentationCoordinator: AppModalPresentationCoordinator
    let connectionSecurityPrompt: ConnectionSecurityPrompt
    let developerMetrics = DeveloperMetricsModel()
    private let suspensionWatchdog = ApplicationSuspensionWatchdog()
    @ObservationIgnored
    private var backgroundNotificationObserver: NSObjectProtocol?
    private var activeNotificationObserver: NSObjectProtocol?
    @ObservationIgnored
    private var memoryWarningObserver: NSObjectProtocol?
    private var applicationBackgroundedAt: Date?
    private var suspendedPlaybackPresentation: PlaybackPresentation?
    private var suspendedPlaybackPositionSeconds: Double?
    private var lastForegroundRecoveryAt: Date?
    private var suspendedRestoreTask: Task<Void, Never>?
    private var suspendedPauseTask: Task<Void, Never>?
    private let certificateChangePlaybackBoundary: ServerCertificateChangePlaybackBoundary
    let spatialPlatformEffectCoordinator: SpatialPlatformEffectCoordinator
    #if DEBUG
        let playbackSwitchStateRing = PlaybackSwitchStateRing(capacity: 2_048)
    #endif

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
#if DEBUG
        PlaybackTrace.installSink { DebugTraceMirror.shared.append("pbtrace \($0)") }
        MediaSourceDebugTrace.installSink { DebugTraceMirror.shared.append("mstrace \($0)") }
#endif
#if DEBUG
        let isUITesting = environment["ENCHRON_UI_TESTING"] == "1"
        let mediaLibraryDefaultsSuiteName = isUITesting ? "app.enchron.ui-testing" : nil
        let regressionPreferencesSuiteName = environment[
            "ENCHRON_DEVICE_REGRESSION_PREFERENCES_SUITE"
        ].flatMap { value in
            value == "app.enchron.device-regression" ? value : nil
        }
        let preferencesSuiteName = isUITesting
            ? "app.enchron.ui-testing"
            : regressionPreferencesSuiteName
        let mediaStateSuiteName = Self.mediaStateSuiteName(
            isUITesting: isUITesting,
            environment: environment
        )
        let preferencesDefaults: UserDefaults
        if let preferencesSuiteName {
            preferencesDefaults = UserDefaults(suiteName: preferencesSuiteName) ?? .standard
            if isUITesting {
                preferencesDefaults.removePersistentDomain(forName: preferencesSuiteName)
            } else if let resetToken = environment[
                "ENCHRON_DEVICE_REGRESSION_PREFERENCES_RESET_TOKEN"
            ], preferencesDefaults.string(
                forKey: "enchron.deviceRegressionPreferencesResetToken"
            ) != resetToken {
                preferencesDefaults.removePersistentDomain(forName: preferencesSuiteName)
                preferencesDefaults.set(
                    resetToken,
                    forKey: "enchron.deviceRegressionPreferencesResetToken"
                )
            }
        } else {
            preferencesDefaults = .standard
        }
        if let mediaStateSuiteName,
           mediaStateSuiteName != preferencesSuiteName,
           let mediaStateDefaults = UserDefaults(suiteName: mediaStateSuiteName) {
            let resetToken = environment[
                "ENCHRON_TEST_MEDIA_STATE_RESET_TOKEN"
            ]
            let storedResetTokenKey =
                "enchron.spatialAcceptanceMediaStateResetToken"
            if resetToken == nil
                || mediaStateDefaults.string(forKey: storedResetTokenKey)
                    != resetToken {
                mediaStateDefaults.removePersistentDomain(
                    forName: mediaStateSuiteName
                )
                if let resetToken {
                    mediaStateDefaults.set(
                        resetToken,
                        forKey: storedResetTokenKey
                    )
                }
            }
        }

        let playbackSpeedOverride = environment["ENCHRON_PLAYBACK_SPEED_OVERRIDE"].flatMap(Double.init)
            .map { PlaybackModel.PlaybackSpeed($0).value }
        let preferencesStore = UserDefaultsStore(
            defaults: preferencesDefaults,
            playbackSpeedOverride: playbackSpeedOverride
        )
        if isUITesting {
            preferencesStore.savePreferences(
                .init(resumePolicy: .alwaysStartFromBeginning)
            )
        }
#else
        let mediaLibraryDefaultsSuiteName: String? = nil
        let preferencesSuiteName: String? = nil
        let mediaStateSuiteName: String? = nil
        let preferencesStore = UserDefaultsStore(defaults: .standard)
#endif
        let screenPositionStore = PlaybackPresentationStorage.makeScreenPositionStore(
            suiteName: preferencesSuiteName
        )
        let playbackSessionModel = PlaybackSessionModel(
            playbackPresentationModel: PlaybackPresentationModel(
                screenPositionStore: screenPositionStore
            )
        )
        let playbackRuntime = PlaybackRuntime()
        ArtworkNetworkConfiguration.use(
            session: MediaSourceNetwork.shared.session,
            imageProvider: {
                ArtworkStore.shared.image(for: ArtworkKey(remoteImageURL: $0))
            },
            imageStorer: {
                try ArtworkStore.shared.store($1, for: ArtworkKey(remoteImageURL: $0))
            }
        )
        let modalPresentationCoordinator = AppModalPresentationCoordinator()
        let connectionSecurityPrompt = ConnectionSecurityPrompt(
            modalPresentationCoordinator: modalPresentationCoordinator
        )
        ServerTrustPolicy.shared.approvalHandler = {
            [weak connectionSecurityPrompt, weak playbackRuntime] approval in
            let phase = playbackRuntime?.currentLaunchRequest == nil
                ? "connection"
                : "playback"
            let certificate = approval.certificate
            SurfaceInputProbes.record(
                "certificateBoundary promptRequested phase=\(phase)"
                    + " address=\(certificate.address)"
                    + " fingerprint=\(certificate.sha256Fingerprint)",
                retention: .evidence
            )
            return await connectionSecurityPrompt?
                .requestApproval(for: .unverifiedCertificate(approval)) ?? false
        }
        CleartextExposurePolicy.shared.approvalHandler = {
            [weak connectionSecurityPrompt] host in
            SurfaceInputProbes.record(
                "cleartextBoundary promptRequested host=\(host)",
                retention: .evidence
            )
            return await connectionSecurityPrompt?
                .requestApproval(for: .cleartextCredentials(host: host)) ?? false
        }
        let playbackVideoEntityStore = PlaybackVideoEntityStore()
        let launcher = PlaybackLaunchCoordinator(
            playbackRuntime: playbackRuntime,
            mediaStateSuiteName: mediaStateSuiteName,
            preferencesProvider: preferencesStore
        )
        let certificateChangePlaybackBoundary = ServerCertificateChangePlaybackBoundary(
            hasActivePlayback: { [weak playbackRuntime] in
                playbackRuntime?.currentLaunchRequest != nil
            },
            isPlaybackPlaying: { [weak playbackRuntime] in
                playbackRuntime?.productLifecycle == .playing
            },
            pausePlayback: { [weak playbackRuntime] in
                playbackRuntime?.pause()
            },
            setUserVisibleIssue: { [weak playbackRuntime] issue in
                playbackRuntime?.setUserVisibleIssue(issue)
            },
            recordDiagnostic: {
                SurfaceInputProbes.record($0, retention: .evidence)
            }
        )
        let launcherPlaybackObservationHandler = playbackRuntime.onPlaybackObservation
        playbackRuntime.onPlaybackObservation = {
            [weak certificateChangePlaybackBoundary] observation in
            launcherPlaybackObservationHandler?(observation)
            certificateChangePlaybackBoundary?.receive(observation)
        }
        ServerTrustPolicy.shared.certificateChangeHandler = {
            [weak certificateChangePlaybackBoundary] change in
            certificateChangePlaybackBoundary?.receive(change)
        }
        let serverClientIdentity = MediaServerClientIdentity(
            name: "Enchron",
            version: Bundle.main.object(
                forInfoDictionaryKey: "CFBundleShortVersionString"
            ) as? String ?? "1",
            deviceName: UIDevice.current.name,
            deviceID: UIDevice.current.identifierForVendor?.uuidString ?? "Enchron-visionOS"
        )
        let embyClient = MediaBrowserClient(clientIdentity: serverClientIdentity)
        let embyNavigation = MediaServerNavigationModel()
        let embySession = MediaServerSessionViewModel(
            client: embyClient,
            navigation: embyNavigation
        )
#if DEBUG
        embySession.diagnosticProbe = {
            SurfaceInputProbes.record($0, retention: .evidence)
        }
#endif
        let serverSources = MediaServerSources(embySession: embySession, identity: serverClientIdentity)
        let embyConnection = MediaServerConnectionViewModel(session: embySession)
        let embyHome = MediaServerHomeViewModel(client: embyClient, session: embySession)
        let embySearch = MediaServerSearchViewModel(client: embyClient, session: embySession)
        playbackSessionModel.controlsTransitionAnimation = DesignTokens.AnimationToken.controlsTransition
        playbackSessionModel.controlsAutoHideContext = { [weak playbackRuntime] in
            (playbackRuntime?.lifecycle == .playing, String(describing: playbackRuntime?.lifecycle))
        }
        launcher.onPlaybackModeEntryStarted = { [weak playbackSessionModel] mode, isColdLaunch in
            guard let playbackSessionModel else { return mode }
            playbackSessionModel.showControls = false
            guard isColdLaunch else {
                return switch playbackSessionModel.playbackPresentation {
                case .window, .docked: .window
                case .portal, .panorama: .panorama
                }
            }
            let family: PresentationContentFamily = switch mode {
            case .window: .flat
            case .panorama: .panoramic
            }
            playbackSessionModel.prepareColdPlaybackLaunch(for: family)
            return mode
        }
        launcher.onEffectiveMediaFormatApplied = {
            [weak playbackSessionModel, weak playbackRuntime, weak launcher] interpretation in
            guard let playbackSessionModel, let playbackRuntime else { return }
            let resolution = EffectiveMediaFormatPresentationResolver.resolve(
                interpretation,
                from: playbackSessionModel.playbackPresentation
            )
            do {
                switch resolution {
                case .unchanged:
                    guard playbackRuntime.technicalSessionFormatReplacementIsPending else {
                        return
                    }
                    Task { @MainActor [
                        weak playbackSessionModel,
                        weak playbackRuntime,
                        weak launcher
                    ] in
                        guard let playbackSessionModel, let playbackRuntime else { return }
                        SurfaceInputProbes.record(
                            "formatRebuild begin"
                                + " lifecycle=\(playbackRuntime.productLifecycle)"
                                + " presentation=\(String(describing: playbackRuntime.attachedPresentation))"
                        )
                        do {
                            try await playbackRuntime
                                .rebuildTechnicalSessionForCurrentPresentation()
                            SurfaceInputProbes.record(
                                "formatRebuild ok"
                                    + " lifecycle=\(playbackRuntime.productLifecycle)"
                            )
                        } catch {
                            SurfaceInputProbes.record(
                                "formatRebuild failed"
                                    + " lifecycle=\(playbackRuntime.productLifecycle)"
                                    + " error=\(error)"
                            )
                            await launcher?.stopPlaybackAndWait(reason: .failure)
                            playbackSessionModel.requestStoppedPlaybackCleanup()
                            playbackRuntime.setUserVisibleIssue(.presentationConversionFailed)
                        }
                    }
                case .present(let target):
                    let placement = EffectiveMediaFormatPresentationPlacementPolicy.placement(
                        target: target,
                        current: playbackSessionModel.playbackPresentation,
                        attachedPresentation: playbackRuntime.attachedPresentation
                    )
                    switch placement {
                    case .placeDirectly(let family):
                        SurfaceInputProbes.record(
                            "formatPresentation placed target=\(target.rawValue)"
                                + " from=\(playbackSessionModel.playbackPresentation.rawValue)"
                                + " reason=sessionNotAttached",
                            retention: .evidence
                        )
                        playbackSessionModel.prepareColdPlaybackLaunch(for: family)
                    case .transition:
                        let sessionWillPlayOnAttach = playbackRuntime.attachedPresentation == nil
                        _ = try playbackSessionModel.requestPlaybackPresentation(
                            target,
                            mediaSessionID: playbackRuntime.activeSessionID,
                            wasPlaying: sessionWillPlayOnAttach
                                || playbackRuntime.productLifecycle == .playing
                        )
                    }
                }
            } catch {
                Self.logger.error(
                    "format presentation resolution failed error=\(error.localizedDescription, privacy: .public)"
                )
                playbackRuntime.setUserVisibleIssue(.presentationTransitionFailed)
            }
        }
        playbackVideoEntityStore.onRealityKitContentTypeChanged = nil
#if DEBUG
        let fixtureSourceID = UUID(uuidString: "00000000-0000-0000-0000-000000000101")!
        let uiTestDataset = environment["ENCHRON_UI_TEST_LIBRARY_DATASET"]
            .flatMap(MediaLibraryFeature.UITestDataset.init(rawValue:))
            ?? .standard
#endif
#if DEBUG
        let mediaLibraryFeature = MediaLibraryFeature(
            sourceMode: isUITesting
                ? .uiTestFixture(sourceID: fixtureSourceID, dataset: uiTestDataset)
                : .production,
            defaultsSuiteName: mediaLibraryDefaultsSuiteName,
            viewingStateProvider: Self.viewingStateProvider(launcher),
            durationProbe: Self.durationProbe(launcher),
            onPlay: {
                SurfaceInputProbes.record("openRequestForwarded")
                launcher.requestPlayback($0.playbackLaunchRequest)
            }
        )
#else
        let mediaLibraryFeature = MediaLibraryFeature(
            defaultsSuiteName: mediaLibraryDefaultsSuiteName,
            viewingStateProvider: Self.viewingStateProvider(launcher),
            durationProbe: Self.durationProbe(launcher),
            onPlay: {
                SurfaceInputProbes.record("openRequestForwarded")
                launcher.requestPlayback($0.playbackLaunchRequest)
            }
        )
#endif
        let mediaLibrary = mediaLibraryFeature.library
#if DEBUG
        mediaLibrary.diagnosticProbe = { SurfaceInputProbes.record($0) }
#endif
        let browser = mediaLibraryFeature.browser
        mediaLibrary.playbackPreparation = launcher.preparation
        browser.playbackPreparation = launcher.preparation

        launcher.nextFileProvider = {
            [weak serverSources, weak mediaLibrary, weak browser, weak playbackRuntime] in
            switch playbackRuntime?.currentLaunchRequest?.collectionOrigin {
            case .mediaLibrary:
                return await mediaLibrary?.nextPlaybackItem()?.playbackLaunchRequest
            case .mediaServer:
                return await serverSources?.playbackSession(for: playbackRuntime?.currentLaunchRequest)?.nextPlaybackRequest()
            case .sourceDirectory:
                return await browser?.nextPlaybackItem()?.playbackLaunchRequest
            case .standalone, nil:
                return nil
            }
        }
        launcher.hasNextPlaybackItemProvider = {
            [weak serverSources, weak mediaLibrary, weak browser, weak playbackRuntime] in
            switch playbackRuntime?.currentLaunchRequest?.collectionOrigin {
            case .mediaLibrary:
                return mediaLibrary?.hasNextPlaybackItem ?? false
            case .mediaServer:
                return serverSources?.playbackSession(for: playbackRuntime?.currentLaunchRequest)?.hasNextPlaybackRequest ?? false
            case .sourceDirectory:
                return browser?.hasNextPlaybackItem ?? false
            case .standalone, nil:
                return false
            }
        }
        launcher.playbackQueueProvider = {
            [weak serverSources, weak mediaLibrary, weak browser, weak playbackRuntime] in
            switch playbackRuntime?.currentLaunchRequest?.collectionOrigin {
            case .mediaLibrary:
                return mediaLibrary?.mediaCollectionSnapshot.playbackQueueSnapshot ?? .empty
            case .mediaServer:
                return serverSources?.playbackSession(for: playbackRuntime?.currentLaunchRequest)?.playbackQueue ?? .empty
            case .sourceDirectory:
                return browser?.mediaCollectionSnapshot.playbackQueueSnapshot ?? .empty
            case .standalone, nil:
                return .empty
            }
        }
        launcher.queueSelectionProvider = {
            [weak serverSources, weak mediaLibrary, weak browser, weak playbackRuntime] id in
            switch playbackRuntime?.currentLaunchRequest?.collectionOrigin {
            case .mediaLibrary:
                return await mediaLibrary?.playbackItem(forCollectionItemID: id)?.playbackLaunchRequest
            case .mediaServer:
                return await serverSources?.playbackSession(for: playbackRuntime?.currentLaunchRequest)?.playbackRequest(forQueueID: id)
            case .sourceDirectory:
                return await browser?.playbackItem(forCollectionItemID: id)?.playbackLaunchRequest
            case .standalone, nil:
                return nil
            }
        }
        launcher.onViewingStatesCleared = { [weak mediaLibrary, weak browser] in
            mediaLibrary?.refreshViewingStates()
            browser?.refreshViewingStates()
        }
        launcher.onPlaybackStopRequested = { [weak mediaLibrary, weak browser] in
            mediaLibrary?.refreshViewingStates()
            browser?.refreshViewingStates()
        }

        let preferences = preferencesStore.loadPreferences()
#if DEBUG
        if let override = environment["ENCHRON_CONTROLS_AUTO_HIDE_SECONDS"].flatMap(Int.init),
           override > 0 {
            playbackSessionModel.controlsAutoHideSeconds = override
        } else {
            playbackSessionModel.controlsAutoHideSeconds = preferences.controlsAutoHideSeconds
        }
#else
        playbackSessionModel.controlsAutoHideSeconds = preferences.controlsAutoHideSeconds
#endif

        let appModel = AppModel()
        self.appModel = appModel
        self.playbackSessionModel = playbackSessionModel
        self.playbackRuntime = playbackRuntime
        self.playbackVideoEntityStore = playbackVideoEntityStore
        mediaServerSources = serverSources
        embyNavigationModel = embyNavigation
        embySessionViewModel = embySession
        embyConnectionViewModel = embyConnection
        embyHomeViewModel = embyHome
        embySearchViewModel = embySearch
        let spatialPlatformEffectCoordinator = SpatialPlatformEffectCoordinator(
            session: playbackSessionModel,
            playbackRuntime: playbackRuntime,
            playbackVideoEntityStore: playbackVideoEntityStore,
            setEnvironmentHomeVisible: { visible in
                appModel.isEnvironmentHomeCompact = false
                appModel.selectedTab = visible ? .environment : .files
            },
            stopPlaybackForFailedPresentationTransfer: { [weak launcher] in
                await launcher?.stopPlaybackAndWait(reason: .failure)
            },
            persistSettledPlaybackMode: { [weak launcher] presentation in
                let mode: PersistedPlaybackMode = switch presentation {
                case .window, .docked: .window
                case .portal, .panorama: .panorama
                }
                launcher?.savePlaybackMode(mode)
            }
        )
        self.spatialPlatformEffectCoordinator = spatialPlatformEffectCoordinator
        playbackRuntime.setSessionLifecycleHandler { [weak spatialPlatformEffectCoordinator] event in
            spatialPlatformEffectCoordinator?.playbackSessionLifecycleChanged(event)
        }
        playbackRuntime.onResumeHealingRequired = { [weak playbackRuntime, weak launcher, weak playbackSessionModel] in
            guard let playbackRuntime, let launcher, let playbackSessionModel else { return false }
            var presentation = playbackSessionModel.playbackPresentation
            if presentation.usesImmersiveSpace,
               playbackSessionModel.immersiveSpaceResidency != .open {
                presentation = .window
            }
            let position = playbackRuntime.playbackPosition.seconds
            let resumeAt = position.isFinite && position > 0 ? position : nil
            return launcher.healResumeAtBackendFailure(
                resumeAt: resumeAt,
                playbackMode: presentation == .panorama ? .panorama : .window
            )
        }
        fileBrowsingViewModel = browser
        mediaLibraryViewModel = mediaLibrary
        mediaLibraryUIState = mediaLibraryFeature.uiState
        playbackLauncher = launcher
        let settings = SettingsViewModel(store: preferencesStore) { [weak playbackSessionModel] preferences in
            playbackSessionModel?.playbackShortcutsEnabled = preferences.playbackShortcutsEnabled
            playbackSessionModel?.holdPlaybackSpeed = preferences.holdPlaybackSpeed
        }
        settings.onArtworkCacheCleared = { [weak mediaLibrary, weak browser] in
            mediaLibrary?.forgetArtwork()
            browser?.refreshViewingStates()
        }
        settingsViewModel = settings
        self.connectionSecurityPrompt = connectionSecurityPrompt
        self.certificateChangePlaybackBoundary = certificateChangePlaybackBoundary
        self.modalPresentationCoordinator = modalPresentationCoordinator
#if DEBUG
        /// The simulation lane runs the same model and UI against a backend that
        /// owns no socket, so the app-side behaviour can be driven with no host.
        let streamingBackend: any StreamingBackend =
            ProcessInfo.processInfo.environment["ENCHRON_STREAMING_BACKEND"] == "simulated"
                ? SimulatedStreamingBackend()
                : MoonlightStreamingBackend.shared
        self.streamingModel = StreamingModel(backend: streamingBackend)
#else
        self.streamingModel = StreamingModel(backend: MoonlightStreamingBackend.shared)
#endif
        self.streamingModel.onSessionChanged = { [weak playbackRuntime] session in
            playbackRuntime?.setExternalVideoInformation(
                session?.streamingPlaybackInformation
            )
        }
        #if DEBUG
            playbackSessionModel.playbackSwitchPresentationRequestHandler = { [weak playbackSwitchStateRing, weak playbackRuntime] _, target in
                playbackRuntime?.debugCapturePlaybackSwitchRendererState()
                _ = playbackSwitchStateRing?.beginSwitch(
                    kind: .presentation,
                    targetPresentation: target,
                    at: DispatchTime.now().uptimeNanoseconds
                )
            }
            playbackSessionModel.playbackSwitchPresentationSettlementHandler = { [weak playbackSwitchStateRing] presentation in
                playbackSwitchStateRing?.settlePresentation(presentation)
            }
            playbackRuntime.debugSetPlaybackFormatSwitchHandler { [weak playbackSwitchStateRing, weak playbackSessionModel, weak playbackRuntime] in
                playbackRuntime?.debugCapturePlaybackSwitchRendererState()
                _ = playbackSwitchStateRing?.beginSwitch(
                    kind: .format,
                    targetPresentation: playbackSessionModel?.playbackPresentation,
                    at: DispatchTime.now().uptimeNanoseconds
                )
            }
        #endif
        spatialPlatformEffectCoordinator.onImmersiveSpaceScenePhaseChanged = {
            [weak self] previous, current in
            self?.handleImmersiveSpaceScenePhaseTransition(
                from: previous,
                to: current
            )
        }
        spatialPlatformEffectCoordinator.onSuspendedPlaybackRecoveryRequired = { [weak self] in
            self?.attemptSuspendedPlaybackRestore(origin: "immersiveCollapse")
        }
        suspensionWatchdog.onResumeFromSuspension = { [weak self] gap in
            self?.handleResumeFromSuspension(gap: gap)
        }
        spatialPlatformEffectCoordinator.onPlayerWindowClosedByWearer = {
            [weak self, weak launcher] in
            guard let self else { return }
            if self.playbackRuntime.externalVideoSessionID != nil {
                SurfaceInputProbes.record(
                    "playerWindowScene closedByWearer endingExternalSession",
                    retention: .evidence
                )
                self.streamingModel.endStream()
                self.playbackRuntime.endExternalVideoSession()
                return
            }
            SurfaceInputProbes.record(
                "playerWindowScene closedByWearer stoppingPlayback",
                retention: .evidence
            )
            launcher?.stopPlayback(reason: .windowClosedByWearer)
        }
        playbackRuntime.externalVideoSessionDidEnd = { [weak self] in
            guard let self, self.streamingModel.session != nil else { return }
            self.streamingModel.releaseInputs(cause: "session-ended")
            self.streamingModel.disconnect()
        }
        playbackRuntime.externalVideoRendererRebuild = { [weak self] in
            guard let renderer = self?.streamingModel.rebuildRendererGraphForPresentation()
            else { return nil }
            return PlaybackExternalVideoRenderer(renderer: renderer)
        }
        suspensionWatchdog.start()
        backgroundNotificationObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.streamingModel.session != nil else { return }
                SurfaceInputProbes.record(
                    "applicationBackgrounded suspendingStream",
                    retention: .evidence
                )
                self.streamingModel.suspendForBackground()
            }
        }
        activeNotificationObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.streamingModel.resumeFromBackground()
            }
        }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                EnvironmentSceneMapping.evictAll()
            }
        }
    }

    /// Whether a playback session is holding the source stream. A suspended
    /// preparation tears that stream down and `resume()` does not rebuild it,
    /// so these states must not be suspended away.
    private var holdsLivePlaybackSession: Bool {
        guard playbackRuntime.hasActivePlaybackRequest else { return false }
        switch playbackRuntime.productLifecycle {
        case .playing, .paused, .ready:
            return true
        case .idle, .loading, .failed, .ended:
            return false
        }
    }

    func handleScenePhaseTransition(to current: ScenePhase) {
        if current == .background {
            if !holdsLivePlaybackSession {
                playbackLauncher.preparation.suspend()
            }
            applicationBackgroundedAt = Date()
            lastForegroundRecoveryAt = nil
            suspendedPlaybackPresentation = playbackSessionModel
                .playbackPresentation
            let livePosition = playbackRuntime.playbackPosition.seconds
            suspendedPlaybackPositionSeconds =
                livePosition.isFinite && livePosition > 0 ? livePosition : nil
            playbackLauncher.flushViewingProgress()
            let wasPlaying = playbackRuntime.productLifecycle == .playing
            if wasPlaying {
                playbackRuntime.pause()
            }
            SurfaceInputProbes.record(
                "applicationBackgrounded lifecycle=\(playbackRuntime.productLifecycle.rawValue)"
                    + " position=\(playbackRuntime.playbackPosition.seconds)"
                    + " presentation=\(playbackSessionModel.playbackPresentation.rawValue)"
                    + " pauseRequested=\(wasPlaying)",
                retention: .evidence
            )
            return
        }
        guard current == .active else { return }
        playbackLauncher.preparation.resume()
        let backgroundDuration = applicationBackgroundedAt
            .map { Date().timeIntervalSince($0) }
        if let backgroundDuration {
            applicationBackgroundedAt = nil
            SurfaceInputProbes.record(
                "backgroundReturnDetected"
                    + " duration=\(String(format: "%.1f", backgroundDuration))"
                    + " presentation=\(playbackSessionModel.playbackPresentation.rawValue)"
                    + " lifecycle=\(playbackRuntime.productLifecycle.rawValue)",
                retention: .evidence
            )
            handleReturnToForeground(origin: "active")
        }
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            await spatialPlatformEffectCoordinator
                .flushStaleImmersiveSpaceRecord()
            spatialPlatformEffectCoordinator.handleApplicationDidBecomeActive()
        }
    }

    private func handleResumeFromSuspension(gap: TimeInterval) {
        SurfaceInputProbes.record(
            "suspensionResumeDetected"
                + " gap=\(String(format: "%.1f", gap))"
                + " presentation=\(playbackSessionModel.playbackPresentation.rawValue)"
                + " immersiveResidency=\(playbackSessionModel.immersiveSpaceResidency)"
                + " lifecycle=\(playbackRuntime.productLifecycle.rawValue)",
            retention: .evidence
        )
        playbackLauncher.preparation.resume()
        handleReturnToForeground(origin: "suspensionWatchdog")
        Task { @MainActor [weak self] in
            await self?.spatialPlatformEffectCoordinator
                .flushStaleImmersiveSpaceRecord()
            self?.spatialPlatformEffectCoordinator
                .handleApplicationDidBecomeActive()
        }
    }

    private func handleReturnToForeground(origin: String) {
        let now = Date()
        if let lastForegroundRecoveryAt,
           now.timeIntervalSince(lastForegroundRecoveryAt) < 2 {
            return
        }
        lastForegroundRecoveryAt = now
        playbackRuntime.noteForegroundReturn()
        evaluateResumedPlayback(origin: origin)
    }

    private func handleImmersiveSpaceScenePhaseTransition(
        from previous: ScenePhase,
        to current: ScenePhase
    ) {
        guard current == .active else { return }
        playbackLauncher.preparation.resume()
        Task { @MainActor [weak self] in
            await Task.yield()
            await self?.spatialPlatformEffectCoordinator
                .flushStaleImmersiveSpaceRecord()
            self?.spatialPlatformEffectCoordinator
                .handleApplicationDidBecomeActive()
        }
    }

    private func evaluateResumedPlayback(origin: String) {
        switch playbackRuntime.productLifecycle {
        case .playing:
            playbackRuntime.pause()
        case .loading, .ready:
            pauseSuspendedPlaybackWhenPlayable()
        case .paused:
            preparePlaybackForResume(origin: origin)
            playbackRuntime.prepareRendererForResume()
        case .ended:
            break
        case .idle:
            guard playbackRuntime.currentLaunchRequest != nil else { break }
            attemptSuspendedPlaybackRestore(origin: origin)
        case .failed:
            attemptSuspendedPlaybackRestore(origin: origin)
        }
    }

    /// The loopback bridge that serves a network source loses its listeners
    /// while the app is away. A session still holding the old endpoints reads
    /// into a bridge that is gone: the reopen stalls for as long as it takes to
    /// time out, the resume is failed, and the app reloads the whole session.
    /// Rebuild the bridge on the way back and hand the session its new URL.
    /// Makes the coming tap on play cost nothing. The bridge that serves a
    /// network source does not survive the app being suspended, and the session
    /// holding its old endpoints cannot be resumed, so the session is
    /// re-established here — while the app is active and nobody is waiting —
    /// at its position and left paused. Whether the user then plays is theirs
    /// to decide; the app's part is to have it ready.
    private func preparePlaybackForResume(origin: String) {
        let position = playbackRuntime.playbackPosition.seconds
        let resumeAt = position.isFinite && position > 0 ? position : nil
        let presentation = suspendedPlaybackPresentation
            ?? playbackSessionModel.playbackPresentation
        guard playbackLauncher.preparePausedPlaybackForResume(
            resumeAt: resumeAt,
            playbackMode: presentation == .panorama ? .panorama : .window
        ) else { return }
        SurfaceInputProbes.record(
            "resumePreparation.requested origin=\(origin)"
                + " resumeAt=\(String(describing: resumeAt))",
            retention: .evidence
        )
    }

    private func pauseSuspendedPlaybackWhenPlayable() {
        suspendedPauseTask?.cancel()
        suspendedPauseTask = Task { @MainActor [weak self] in
            for _ in 0..<30 {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, Task.isCancelled == false else { return }
                if playbackRuntime.productLifecycle == .playing {
                    playbackRuntime.pause()
                    return
                }
                if playbackRuntime.productLifecycle != .loading,
                   playbackRuntime.productLifecycle != .ready {
                    return
                }
            }
        }
    }

    private func attemptSuspendedPlaybackRestore(origin: String) {
        var targetPresentation = suspendedPlaybackPresentation
            ?? playbackSessionModel.playbackPresentation
        if targetPresentation.usesImmersiveSpace,
           playbackSessionModel.immersiveSpaceResidency != .open {
            targetPresentation = .window
        }
        let livePosition = playbackRuntime.playbackPosition.seconds
        let snapshotPosition = suspendedPlaybackPositionSeconds
        let resumePosition = snapshotPosition ?? livePosition
        let resumeAt = resumePosition.isFinite && resumePosition > 0
            ? resumePosition : nil
        guard playbackLauncher.healResumeAtBackendFailure(
            resumeAt: resumeAt,
            playbackMode: targetPresentation == .panorama
                ? .panorama
                : .window
        ) else {
            finishSuspendedPlaybackRestore(
                outcome: "relaunchRejected",
                origin: origin
            )
            return
        }
        playbackRuntime.setUserVisibleIssue(nil)
        SurfaceInputProbes.record(
            "suspendedPlaybackRestore origin=\(origin)"
                + " presentation=\(targetPresentation.rawValue)"
                + " resumeAt=\(String(describing: resumeAt))",
            retention: .evidence
        )
        suspendedRestoreTask?.cancel()
        suspendedRestoreTask = Task { @MainActor [weak self] in
            await self?.watchSuspendedPlaybackRestore(
                targetPresentation: targetPresentation,
                origin: origin
            )
        }
    }

    private func watchSuspendedPlaybackRestore(
        targetPresentation: PlaybackPresentation,
        origin: String
    ) async {
        var presentationRestored = targetPresentation
            .usesImmersiveSpace == false
        restoreLoop: for _ in 0..<90 {
            guard Task.isCancelled == false else { return }
            if let stale = playbackRuntime.userVisibleIssue?.activePlaybackFailure,
               stale.requestID != playbackRuntime.currentLaunchRequest?.id {
                playbackRuntime.setUserVisibleIssue(nil)
            }
            if let issue = playbackRuntime.userVisibleIssue,
               issue.interruptsPlayback {
                SurfaceInputProbes.record(
                    "suspendedPlaybackRestoreYieldedToIssue origin=\(origin)"
                        + " issue=\(issue.category.rawValue)"
                        + " lifecycle=\(playbackRuntime.productLifecycle.rawValue)",
                    retention: .evidence
                )
                suspendedRestoreTask = nil
                return
            }
            switch playbackRuntime.productLifecycle {
            case .playing:
                playbackRuntime.pause()
            case .paused:
                if presentationRestored {
                    SurfaceInputProbes.record(
                        "suspendedPlaybackRestoreCompleted origin=\(origin)",
                        retention: .evidence
                    )
                    suspendedRestoreTask = nil
                    return
                }
                guard let mediaSessionID = playbackRuntime.activeSessionID,
                      mediaSessionID.isEmpty == false else { break restoreLoop }
                do {
                    _ = try playbackSessionModel.requestPlaybackPresentation(
                        targetPresentation,
                        mediaSessionID: mediaSessionID,
                        wasPlaying: false
                    )
                    presentationRestored = true
                } catch {
                    SurfaceInputProbes.record(
                        "suspendedPlaybackRestorePresentationRequestFailed"
                            + " origin=\(origin)"
                            + " presentation=\(targetPresentation.rawValue)"
                            + " lifecycle=\(playbackRuntime.productLifecycle.rawValue)",
                        retention: .evidence
                    )
                    suspendedRestoreTask = nil
                    return
                }
            case .idle:
                if playbackRuntime.currentLaunchRequest == nil {
                    break restoreLoop
                }
            default:
                break
            }
            try? await Task.sleep(for: .seconds(1))
        }
        finishSuspendedPlaybackRestore(
            outcome: "unrecoverable",
            origin: origin
        )
    }

    private func finishSuspendedPlaybackRestore(
        outcome: String,
        origin: String
    ) {
        SurfaceInputProbes.record(
            "suspendedPlaybackRestoreFallback origin=\(origin)"
                + " outcome=\(outcome)"
                + " lifecycle=\(playbackRuntime.productLifecycle.rawValue)",
            retention: .evidence
        )
        suspendedRestoreTask = nil
        if playbackRuntime.userVisibleIssue == nil {
            playbackRuntime.setUserVisibleIssue(.playbackFailed)
        }
    }

#if DEBUG
    static func mediaStateSuiteName(
        isUITesting: Bool,
        environment: [String: String]
    ) -> String? {
        if isUITesting {
            return "app.enchron.ui-testing"
        }
        guard environment["ENCHRON_SPATIAL_ACCEPTANCE"] == "1",
              environment["ENCHRON_TEST_MEDIA_STATE_SUITE"] == "1" else {
            return nil
        }
        return "app.enchron.spatial-acceptance"
    }
#endif

    private static func durationProbe(
        _ launcher: PlaybackLaunchCoordinator
    ) -> MediaDurationProbe {
        { source, identity in
            guard let information = try? await MediaSourceProbe.information(for: source.url),
                  information.durationSeconds > 0 else { return nil }
            await launcher.recordKnownDuration(information.durationSeconds, for: identity)
            return information.durationSeconds
        }
    }

    private static func viewingStateProvider(
        _ launcher: PlaybackLaunchCoordinator
    ) -> MediaViewingStateProvider {
        { identity in
            switch await launcher.viewingState(for: identity) {
            case .resumable(let position, let duration):
                VideoCardViewingState(
                    positionSeconds: position,
                    durationSeconds: duration,
                    isCompleted: false
                )
            case .completed(let duration):
                VideoCardViewingState(
                    positionSeconds: duration,
                    durationSeconds: duration,
                    isCompleted: true
                )
            case nil:
                if let duration = await launcher.knownDuration(for: identity) {
                    VideoCardViewingState(
                        positionSeconds: 0,
                        durationSeconds: duration,
                        isCompleted: false
                    )
                } else {
                    nil
                }
            }
        }
    }
}

private extension MediaPlaybackItem {
    var playbackLaunchRequest: PlaybackLaunchRequest {
        let playbackOrigin: PlaybackCollectionOrigin = switch collectionOrigin {
        case .standalone: .standalone
        case .mediaLibrary: .mediaLibrary
        case .sourceDirectory: .sourceDirectory
        }
        let playbackAddress: PlaybackAddress
        let contentSelection: PlaybackContentSelection
        switch selection {
        case .file:
            contentSelection = .file
        case .bluRayPlaylist(let playlist, let source):
            contentSelection = .bluRayPlaylist(playlist, source: source)
        }
        if case .bluRayPlaylist(_, let source) = selection {
            playbackAddress = PlaybackAddress(discSource: source, byteStreamHandle: byteStreamHandle)
        } else if let byteStreamHandle {
            playbackAddress = PlaybackAddress(byteStreamHandle: byteStreamHandle)
        } else {
            do {
                playbackAddress = try PlaybackAddress(localFileURL: url)
            } catch {
                preconditionFailure("A remote media item reached playback without a byte-stream handle.")
            }
        }
        return PlaybackLaunchRequest(
            source: playbackAddress,
            contentSelection: contentSelection,
            discStreamLanguages: streamLanguages,
            displayName: displayName,
            fileIdentifier: stableIdentifier.map(PlaybackFileIdentifier.init(rawValue:)),
            initialMetadata: PlaybackMediaMetadata(fileSizeInBytes: sizeInBytes),
            collectionOrigin: playbackOrigin,
            versionedIdentity: versionedIdentity,
            trackPreferenceScope: trackPreferenceScope,
            sourceAccess: accessLease,
            externalSubtitleSources: externalSubtitleSources,
            externalSubtitleDiscovery: externalSubtitleDiscovery
        )
    }
}

private extension MediaCollectionSnapshot {
    var playbackQueueSnapshot: PlaybackQueueSnapshot {
        PlaybackQueueSnapshot(entries: entries.map {
            PlaybackQueueEntry(id: $0.id, displayName: $0.displayName, isCurrent: $0.isCurrent)
        })
    }
}

extension EnchronApplication {
    convenience init() {
        let environment = ProcessInfo.processInfo.environment
        self.init(environment: environment)
        #if DEBUG
            installTestCommandChannelIfEnabled(environment: environment)
        #endif
    }
}

extension View {
    func enchronEnvironment(_ application: EnchronApplication) -> some View {
        environment(application.appModel)
            .environment(application.playbackSessionModel)
            .environment(application.playbackRuntime)
            .environment(application.playbackVideoEntityStore)
            .environment(application.spatialPlatformEffectCoordinator)
            .environment(application.mediaServerSources)
            .environment(application.embyNavigationModel)
            .environment(application.embySessionViewModel)
            .environment(application.embyConnectionViewModel)
            .environment(application.embyHomeViewModel)
            .environment(application.embySearchViewModel)
            .environment(application.fileBrowsingViewModel)
            .environment(application.mediaLibraryViewModel)
            .environment(application.mediaLibraryUIState)
            .environment(application.playbackLauncher)
            .environment(application.settingsViewModel)
            .environment(application.streamingModel)
            .environment(application.modalPresentationCoordinator)
            .environment(application.connectionSecurityPrompt)
            .environment(application.developerMetrics)
    }
}

#if DEBUG
nonisolated final class DebugTraceMirror: @unchecked Sendable {
    static let shared = DebugTraceMirror()

    private let lock = NSLock()
    private let handle: FileHandle?
    private let formatter: ISO8601DateFormatter

    private init() {
        formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("trace-probe.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
    }

    func append(_ line: String) {
        let stamped = "\(formatter.string(from: Date())) \(line)\n"
        lock.withLock {
            handle?.write(Data(stamped.utf8))
        }
    }
}
#endif
