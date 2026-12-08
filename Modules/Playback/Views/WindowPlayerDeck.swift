import DesignSystem
import OSLog
import PlaybackCore
import SwiftUI

public enum WindowPlayerDeckSurface: Equatable, Sendable {
    case windowOrnament
    case immersiveSpace
}

public struct WindowPlayerDeckView: View {
    private let logger = Logger(subsystem: "app.enchron", category: "PlayerDeck")
    @Environment(PlaybackSessionModel.self) private var appModel
    @Environment(PlaybackRuntime.self) private var playbackRuntime
    @Environment(PlaybackLaunchCoordinator.self) private var playbackLauncher
    var presentationOverride: PlaybackPresentation?
    var surface: WindowPlayerDeckSurface
    var streamingDockMenuPresented: Binding<Bool>
    var tracksLiveTimeline: Bool
    var onExitPlayback: (() -> Void)?

    public init(
        presentationOverride: PlaybackPresentation? = nil,
        surface: WindowPlayerDeckSurface = .windowOrnament,
        streamingDockMenuPresented: Binding<Bool> = .constant(false),
        tracksLiveTimeline: Bool = true,
        onExitPlayback: (() -> Void)? = nil
    ) {
        self.presentationOverride = presentationOverride
        self.surface = surface
        self.streamingDockMenuPresented = streamingDockMenuPresented
        self.tracksLiveTimeline = tracksLiveTimeline
        self.onExitPlayback = onExitPlayback
    }

    @ViewBuilder
    public var body: some View {
        Group {
            if playbackRuntime.isStreamingPlayback {
                streamingDeck
            } else if usesWindowPlaybackControls {
                windowDeck
            } else {
                PlayerControlDock(
                    live: live,
                    onInteraction: register,
                    controlsVisible: appModel.showControls
                )
                .onHover { appModel.setControlsFocused($0) }
            }
        }
    }

    @ViewBuilder
    private var streamingDeck: some View {
        switch surface {
        case .windowOrnament:
            if resolvedPresentation == .docked {
                StreamingCapsuleDeck(
                    mode: .docked(
                        live.dockedPlacementSettings(
                            onInteraction: register
                        )
                    ),
                    information: playbackRuntime.externalVideoInformation,
                    onInteraction: register,
                    onExitDock: exitImmersive
                )
            } else {
                StreamingCapsuleDeck(
                    mode: .window,
                    information: playbackRuntime.externalVideoInformation,
                    dockMenuPresented: streamingDockMenuPresented,
                    onInteraction: register
                )
            }
        case .immersiveSpace:
            EmptyView()
        }
    }

    @ViewBuilder
    private var windowDeck: some View {
        WindowPlaybackControls(
            live: live,
            onInteraction: register,
            controlsVisible: appModel.showControls
        )
        .onHover { appModel.setControlsFocused($0) }
    }

    private func register() {
        appModel.registerControlsInteraction()
        if appModel.showControls == false {
            withAnimation(DesignTokens.AnimationToken.controlsTransition) {
                appModel.showControls = true
            }
        }
    }

    private var live: FusedPlayerPanelLive {
        let position = tracksLiveTimeline
            ? playbackRuntime.playbackPosition
            : playbackRuntime.timelineState.peekPosition()
        let duration = position.duration
        let transport = PlaybackTransportAvailability(
            lifecycle: playbackRuntime.productLifecycle,
            endedAffordance: playbackLauncher.endedAffordance,
            dataIsReady: playbackRuntime.isWaitingForData == false
        )
        return FusedPlayerPanelLive(
            presentation: resolvedPresentation,
            mediaName: mediaName,
            mediaProfile: playbackRuntime.displayMediaProfile,
            canApplyFormat: playbackRuntime.canEnterSpatialPresentation,
            viewerHeight: appModel.viewerHeight,
            placementLimits: appModel.dockedPlacementLimits,
            screenDistance: appModel.screenDepthOffset,
            screenElevationDegrees: appModel.screenViewAngle,
            projection: playbackRuntime.effectiveProjectionType,
            horizontalFieldOfViewDegrees: playbackRuntime.effectiveHorizontalFieldOfViewDegrees,
            stereoLayout: playbackRuntime.effectiveStereoLayout,
            mediaFormatSummary: playbackRuntime.activeMediaFormatProvenance == .source
                ? playbackRuntime.sourceMediaFormatSummary
                : nil,
            overview: playbackRuntime.overview,
            unmetCapabilities: playbackRuntime.unmetCapabilities,
            mediaFormatProvenance: playbackRuntime.activeMediaFormatProvenance,
            sourceMediaFormatSummary: playbackRuntime.sourceMediaFormatSummary,
            primaryAction: transport.primaryAction,
            primaryActionEnabled: transport.primaryActionEnabled,
            canSkipForward: transport.canSkipForward,
            canStepForward: transport.canStepForward && playbackRuntime.mediaKind == .video,
            playbackShortcutsEnabled: appModel.playbackShortcutsEnabled,
            progress: duration > 0 ? CGFloat(position.seconds / duration) : 0,
            elapsedLabel: PlaybackTimeFormatter.clock(position.seconds),
            durationLabel: PlaybackTimeFormatter.clock(duration),
            duration: duration,
            framesPerSecond: playbackRuntime.displayMediaProfile?.frameRate ?? 0,
            onPlayPause: {
                self.register()
#if DEBUG
                self.appModel.recordSurfaceInputProbe(
                    "playback control delivered action=playPause",
                    retention: .evidence
                )
#endif
                self.togglePlayPause()
            },
            onSkipBackward: {
                self.register()
#if DEBUG
                self.appModel.recordSurfaceInputProbe(
                    "playback control delivered action=rewind",
                    retention: .evidence
                )
#endif
                self.playbackRuntime.skip(by: -15)
            },
            onSkipForward: {
                self.register()
#if DEBUG
                self.appModel.recordSurfaceInputProbe(
                    "playback control delivered action=forward",
                    retention: .evidence
                )
#endif
                self.playbackRuntime.skip(by: 15)
            },
            onSeek: { p in
                self.register()
                self.playbackRuntime.seek(
                    to: Double(p) * duration,
                    event: .progressBar
                )
            },
            onPrecisionSeek: { p in
                self.register()
                self.playbackRuntime.seek(
                    to: Double(p) * duration,
                    event: .precisionTimeline
                )
            },
            onFrameStep: { direction in
                self.register()
                if direction < 0 {
                    self.playbackRuntime.frameStepBackward()
                } else {
                    self.playbackRuntime.frameStepForward()
                }
            },
            onEnterImmersive: {
#if DEBUG
                self.appModel.recordSurfaceInputProbe(
                    "reachability playerPanel delivered action=enterSpatial",
                    retention: .evidence
                )
#endif
                self.enterImmersive()
            },
            onExitSpatial: {
#if DEBUG
                self.appModel.recordSurfaceInputProbe(
                    "reachability playerPanel delivered action=exitSpatial",
                    retention: .evidence
                )
#endif
                self.exitImmersive()
            },
            onExitPlayback: {
                if let onExitPlayback = self.onExitPlayback {
                    onExitPlayback()
                } else {
                    self.playbackLauncher.stopPlayback(reason: .backButton)
                }
            },
            onSetViewerHeight: { height in
                self.register()
                self.appModel.setViewerHeight(height)
            },
            onSetScreenDistance: { distance in
                self.register()
                self.appModel.setScreenDistance(distance)
            },
            onSetScreenElevation: { elevation in
                self.register()
                self.appModel.setScreenElevation(elevation)
            },
            onResetDockedPlacement: {
                self.register()
                self.appModel.resetDockedPlacement()
            },
            onApplyFormat: { projection, horizontalFieldOfViewDegrees, stereo in
                self.applyFormat(
                    projection,
                    horizontalFieldOfViewDegrees,
                    stereo
                )
            },
            onRestoreAutomaticFormat: {
                self.restoreAutomaticFormat()
            },
            onReachabilityAction: { action in
#if DEBUG
                self.appModel.recordSurfaceInputProbe(
                    "reachability playerPanel delivered action=\(action)",
                    retention: .evidence
                )
#endif
            },
            onMenuPresentationEvent: { event in
                self.appModel.systemMenuPresentationChanged(event)
#if DEBUG
                self.appModel.recordSurfaceInputProbe(
                    "reachability top secondary menu event=\(event) menu=panel",
                    retention: .evidence
                )
#endif
            },
            subtitlesEnabled: playbackRuntime.mediaKind != .audioOnly,
            subtitleItems: subtitleItems,
            audioItems: audioItems,
            speedItems: speedItems,
            episodeItems: episodeItems
        )
    }

    private var resolvedPresentation: PlaybackPresentation {
        presentationOverride ?? appModel.playbackPresentation
    }

    private var usesWindowPlaybackControls: Bool {
        resolvedPresentation.usesMainWindow
    }

    private var mediaName: String {
        guard let url = playbackRuntime.currentPlaybackURL else { return "Unknown" }
        let name = url.deletingPathExtension().lastPathComponent
        return name.removingPercentEncoding ?? name
    }

    private func enterPlaybackPresentation(_ presentation: PlaybackPresentation) {
        register()
        guard presentation != appModel.playbackPresentation,
              appModel.pendingSpatialPlatformEffect == nil else { return }
        if presentation.usesImmersiveSpace {
            guard playbackRuntime.canEnterSpatialPresentation else { return }
        }
        do {
            _ = try appModel.requestPlaybackPresentation(
                presentation,
                mediaSessionID: playbackRuntime.activeSessionID,
                wasPlaying: playbackRuntime.productLifecycle == .playing
            )
        } catch {
            logger.error(
                "presentation request failed error=\(error.localizedDescription, privacy: .public)"
            )
            playbackRuntime.setUserVisibleIssue(.presentationTransitionFailed)
        }
    }

    private func enterImmersive() {
        guard let target = appModel.playbackPresentation.enterImmersiveTarget else { return }
        enterPlaybackPresentation(target)
    }

    private func exitImmersive() {
        guard let target = appModel.playbackPresentation.exitImmersiveTarget else { return }
        enterPlaybackPresentation(target)
    }

    private func applyFormat(
        _ projection: PlaybackModel.ProjectionType,
        _ horizontalFieldOfViewDegrees: Int?,
        _ stereo: PlaybackModel.StereoLayout
    ) {
        guard playbackRuntime.canEnterSpatialPresentation else { return }
        register()
        Task {
            do {
                try await playbackLauncher.applyFormat(
                    projection: projection,
                    horizontalFieldOfViewDegrees: horizontalFieldOfViewDegrees,
                    stereo: stereo
                )
            } catch {
                logger.error(
                    "format change failed error=\(error.localizedDescription, privacy: .public)"
                )
                playbackRuntime.setUserVisibleIssue(.mediaFormatChangeFailed)
            }
        }
    }

    private func restoreAutomaticFormat() {
        guard playbackRuntime.canEnterSpatialPresentation else { return }
        register()
        Task {
            do {
                try await playbackLauncher.resetFormat()
            } catch {
                logger.error(
                    "source format restoration failed error=\(error.localizedDescription, privacy: .public)"
                )
                playbackRuntime.setUserVisibleIssue(.mediaFormatChangeFailed)
            }
        }
    }

    private func togglePlayPause() {
        PlaybackTrace.event("ui.playPause.request lifecycle=\(playbackRuntime.lifecycle.label)")
        switch PlaybackTransportAvailability(
            lifecycle: playbackRuntime.productLifecycle,
            endedAffordance: playbackLauncher.endedAffordance
        ).primaryAction {
        case .replay: playbackRuntime.replay()
        case .playNext: playbackLauncher.playEndedContinuation()
        case .pause: playbackRuntime.pause()
        case .play: playbackRuntime.resume()
        }
    }

    private var subtitleItems: [DeckMenuItem] {
        let current = playbackRuntime.currentSubtitleTrackID
        var items = playbackRuntime.availableSubtitleTracks.map { track in
            DeckMenuItem(id: track.id, title: track.displayName, isSelected: current == track.id) {
                self.register()
                Task {
                    do {
                        try await self.playbackLauncher.selectSubtitleTrack(track)
                    } catch {
                        self.logger.error(
                            "subtitle selection failed error=\(error.localizedDescription, privacy: .public)"
                        )
                        if !(error is CancellationError), !Task.isCancelled,
                           !track.id.hasPrefix("external.subtitle.") {
                            self.playbackRuntime.setUserVisibleIssue(.subtitleTrackSelectionFailed)
                        }
                    }
                }
            }
        }
        items.append(
            DeckMenuItem(id: "off", title: String(localized: "Off"), isSelected: current == nil) {
                self.register()
                Task {
                    do {
                        try await self.playbackLauncher.selectSubtitleTrack(nil)
                    } catch {
                        self.logger.error(
                            "subtitle disable failed error=\(error.localizedDescription, privacy: .public)"
                        )
                        if !(error is CancellationError), !Task.isCancelled {
                            self.playbackRuntime.setUserVisibleIssue(.subtitleTrackSelectionFailed)
                        }
                    }
                }
            }
        )
        return items
    }

    private var audioItems: [DeckMenuItem] {
        let current = playbackRuntime.currentAudioTrackID
        return playbackRuntime.availableAudioTracks.map { track in
            DeckMenuItem(id: track.id, title: track.displayName, isSelected: current == track.id) {
                self.register()
                Task {
                    do {
                        try await self.playbackLauncher.selectAudioTrack(track)
                    } catch {
                        self.logger.error(
                            "audio selection failed error=\(error.localizedDescription, privacy: .public)"
                        )
                        self.playbackRuntime.setUserVisibleIssue(.audioTrackSelectionFailed)
                    }
                }
            }
        }
    }

    private var speedItems: [DeckMenuItem] {
        PlaybackModel.PlaybackSpeed.allCases.map { speed in
            DeckMenuItem(
                id: String(speed.value),
                title: Self.formatSpeed(speed.value),
                isSelected: playbackRuntime.currentPlaybackSpeed == speed
            ) {
                self.register()
                self.playbackRuntime.setSpeed(speed)
            }
        }
    }

    private var episodeItems: [DeckMenuItem] {
        playbackLauncher.playbackQueue.entries.enumerated().map { index, entry in
            DeckMenuItem(
                id: entry.id.uuidString,
                title: entry.displayName,
                compactTitle: String(entry.episodeNumber ?? index + 1),
                isSelected: entry.isCurrent
            ) {
                self.register()
                self.playbackLauncher.selectPlaybackQueueItem(entry.id)
            }
        }
    }

    private static func formatSpeed(_ value: Double) -> String {
        if value == value.rounded() {
            return "\(Int(value))×"
        }
        return "\(String(format: "%g", value))×"
    }
}

struct ProductionPlaybackMoreMenu: View {
    private let logger = Logger(subsystem: "app.enchron", category: "PlaybackMoreMenu")
    @Environment(PlaybackSessionModel.self) private var appModel
    @Environment(PlaybackRuntime.self) private var playbackRuntime
    @Environment(PlaybackLaunchCoordinator.self) private var playbackLauncher
    var body: some View {
        PlaybackChromeGlassMenuButton(
            systemName: "ellipsis",
            accessibilityLabel: String(localized: "More"),
            accessibilityIdentifier: "PlayerUI-TopAction-more"
        ) {
            Group {
                if !subtitleItems.isEmpty {
                    Menu("Subtitles") {
                        selectableMenuItems(
                            subtitleItems,
                            category: "subtitles"
                        )
                        .onAppear {
                            recordReachability("menu.subtitles")
                        }
                    }
                    .accessibilityIdentifier("PlayerUI-menu-subtitles")
                    .disabled(playbackRuntime.mediaKind == .audioOnly)
                }
                if !audioItems.isEmpty {
                    Menu("Audio Track") {
                        selectableMenuItems(audioItems, category: "audio")
                    }
                    .accessibilityIdentifier("PlayerUI-menu-audio")
                }
                Menu("Playback Speed") {
                    selectableMenuItems(speedItems, category: "speed")
                }
                .accessibilityIdentifier("PlayerUI-menu-speed")
                if !episodeItems.isEmpty {
                    Menu("Episodes") {
                        selectableMenuItems(episodeItems, category: "episodes")
                    }
                    .accessibilityIdentifier("PlayerUI-menu-episodes")
                }
            }
        }
        .onOpen {
            recordReachability("menu.more")
            reportPresentation(.opened)
        }
        .accessibilityLabel("More playback settings")
#if DEBUG
        .onReceive(
            NotificationCenter.default.publisher(for: .debugMenuSelection)
        ) { notification in
            guard let request = notification.object as? DebugMenuSelectionRequest else {
                return
            }
            handleDebugMenuSelection(request)
        }
#endif
    }

    @ViewBuilder
    private func selectableMenuItems(
        _ items: [DeckMenuItem],
        category: String
    ) -> some View {
        ForEach(items) { item in
            MenuSelectionRow(
                item.title,
                isSelected: item.isSelected,
                identifier: "PlayerUI-menu-\(category)-\(item.id)"
            ) {
                recordReachability("menu.item.\(item.id)")
                reportPresentation(.closedAfterSelection)
                item.action()
            }
        }
    }

#if DEBUG
    private func handleDebugMenuSelection(
        _ request: DebugMenuSelectionRequest
    ) {
        let items: [DeckMenuItem]
        switch request.family {
        case .subtitles:
            items = subtitleItems
        case .audio:
            items = audioItems
        case .speed:
            items = speedItems
        case .episodes:
            items = episodeItems
        default:
            return
        }
        guard items.isEmpty == false else { return }
        request.handle(
            host: .playerUI,
            family: request.family,
            items: items.map { item in
                DebugMenuSelectionItem(
                    id: item.id,
                    title: item.title,
                    isSelected: item.isSelected,
                    select: {
                        recordReachability("menu.item.\(item.id)")
                        reportPresentation(.closedAfterSelection)
                        item.action()
                    }
                )
            }
        )
    }
#endif

    private func register() {
        appModel.registerControlsInteraction()
    }

    private func recordReachability(_ action: String) {
#if DEBUG
        appModel.recordSurfaceInputProbe(
            "reachability top actions delivered action=\(action)",
            retention: .evidence
        )
#endif
    }

    private func reportPresentation(_ event: PlaybackMenuPresentationEvent) {
        appModel.systemMenuPresentationChanged(event)
#if DEBUG
        appModel.recordSurfaceInputProbe(
            "reachability top secondary menu event=\(event) menu=more",
            retention: .evidence
        )
#endif
    }

    private var subtitleItems: [DeckMenuItem] {
        let current = playbackRuntime.currentSubtitleTrackID
        var items = playbackRuntime.availableSubtitleTracks.map { track in
            DeckMenuItem(
                id: track.id,
                title: track.displayName,
                isSelected: current == track.id
            ) {
                register()
                Task {
                    do {
                        try await playbackLauncher.selectSubtitleTrack(track)
                    } catch {
                        logger.error(
                            "subtitle selection failed error=\(error.localizedDescription, privacy: .public)"
                        )
                        if !(error is CancellationError), !Task.isCancelled,
                           !track.id.hasPrefix("external.subtitle.") {
                            playbackRuntime.setUserVisibleIssue(.subtitleTrackSelectionFailed)
                        }
                    }
                }
            }
        }
        items.append(
            DeckMenuItem(id: "off", title: String(localized: "Off"), isSelected: current == nil) {
                register()
                Task {
                    do {
                        try await playbackLauncher.selectSubtitleTrack(nil)
                    } catch {
                        logger.error(
                            "subtitle disable failed error=\(error.localizedDescription, privacy: .public)"
                        )
                        if !(error is CancellationError), !Task.isCancelled {
                            playbackRuntime.setUserVisibleIssue(.subtitleTrackSelectionFailed)
                        }
                    }
                }
            }
        )
        return items
    }

    private var audioItems: [DeckMenuItem] {
        let current = playbackRuntime.currentAudioTrackID
        return playbackRuntime.availableAudioTracks.map { track in
            DeckMenuItem(
                id: track.id,
                title: track.displayName,
                isSelected: current == track.id
            ) {
                register()
                Task {
                    do {
                        try await playbackLauncher.selectAudioTrack(track)
                    } catch {
                        logger.error(
                            "audio selection failed error=\(error.localizedDescription, privacy: .public)"
                        )
                        playbackRuntime.setUserVisibleIssue(.audioTrackSelectionFailed)
                    }
                }
            }
        }
    }

    private var speedItems: [DeckMenuItem] {
        PlaybackModel.PlaybackSpeed.allCases.map { speed in
            DeckMenuItem(
                id: String(speed.value),
                title: Self.formatSpeed(speed.value),
                isSelected: playbackRuntime.currentPlaybackSpeed == speed
            ) {
                register()
                playbackRuntime.setSpeed(speed)
            }
        }
    }

    private var episodeItems: [DeckMenuItem] {
        playbackLauncher.playbackQueue.entries.enumerated().map { index, entry in
            DeckMenuItem(
                id: entry.id.uuidString,
                title: entry.displayName,
                compactTitle: String(entry.episodeNumber ?? index + 1),
                isSelected: entry.isCurrent
            ) {
                register()
                playbackLauncher.selectPlaybackQueueItem(entry.id)
            }
        }
    }

    private static func formatSpeed(_ value: Double) -> String {
        if value == value.rounded() {
            return "\(Int(value))×"
        }
        return "\(String(format: "%g", value))×"
    }
}
