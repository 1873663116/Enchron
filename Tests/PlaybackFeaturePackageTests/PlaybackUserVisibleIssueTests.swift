import Foundation
@testable import Playback
import Testing

private struct PlaybackIssueExpectation {
    let issue: PlaybackUserVisibleIssue
    let category: PlaybackUserVisibleIssueCategory
    let title: String
    let message: String
    let strategy: PlaybackUserVisibleIssueMessageStrategy
    let actions: [PlaybackUserVisibleIssueAction]
    let locations: [PlaybackIssuePresentationLocation]

    init(
        _ issue: PlaybackUserVisibleIssue, _ category: PlaybackUserVisibleIssueCategory,
        _ title: String, _ message: String,
        strategy: PlaybackUserVisibleIssueMessageStrategy = .fixedProductCopy,
        actions: [PlaybackUserVisibleIssueAction] = [.retry, .close],
        locations: [PlaybackIssuePresentationLocation] = [.mainWindow, .immersiveSpace]
    ) {
        self.issue = issue; self.category = category; self.title = title; self.message = message
        self.strategy = strategy; self.actions = actions; self.locations = locations
    }
}

@MainActor
private func activeFailureIssue(_ cause: PlaybackActiveFailure.Cause) -> PlaybackUserVisibleIssue {
    .activePlaybackFailure(PlaybackActiveFailure(
        cause: cause, causalPosition: .init(seconds: 42, duration: 600),
        runtimeGeneration: 7, requestID: URL(fileURLWithPath: "/tests/movie.mkv"), mediaSessionID: "session-7"
    ))
}

@Test("every playback issue category, active failure, certificate change, and codec copy has one exact policy")
@MainActor
func playbackUserVisibleIssuePolicies() {
    let expectations: [PlaybackIssueExpectation] = [
        .init(.mediaOpeningFailed, .mediaOpeningFailed, "Failed to Load", "Unable to open this file."),
        .init(.mediaRequestFailed, .mediaRequestFailed, "Unable to Play", "This item could not be prepared for playback.", actions: [.close], locations: [.mainWindow, .mediaLibrary]),
        .init(.unsupportedVideoCodec(.vc1), .unsupportedVideoCodec, "Unable to Play",
              "This video uses VC-1 video, which Enchron does not support.", strategy: .unsupportedVideoCodecFact, actions: [.close], locations: [.mainWindow]),
        .init(.sourceAccessUnavailable, .sourceAccessUnavailable, "Playback Error", "The original media source is no longer available. Choose it again to restore access."),
        .init(.playbackFailed, .playbackFailed, "Playback Error", "Playback could not continue."),
        .init(.serverCertificateChanged, .serverCertificateChanged, "Server Certificate Changed", "The server certificate changed. Close playback before reconnecting.", actions: [.close]),
        .init(activeFailureIssue(.connectionInterrupted), .connectionInterrupted, "Playback Error", "The connection to this media source was interrupted."),
        .init(.connectionFailed, .connectionFailed, "Connection Failed",
              "Could not connect to the media source. Check the network and try again.", locations: [.mainWindow, .mediaLibrary, .immersiveSpace]),
        .init(activeFailureIssue(.sourceFileMissing), .sourceFileMissing, "Playback Error", "The source file is no longer available."),
        .init(activeFailureIssue(.sourceAccessDenied), .sourceAccessDenied, "Playback Error", "Enchron no longer has permission to read the source file."),
        .init(activeFailureIssue(.mediaDataCorrupt), .mediaDataCorrupt, "Playback Error", "Playback encountered unreadable media data."),
        .init(activeFailureIssue(.rendererRequiresFlush), .rendererRequiresFlush, "Playback Error", "The video decoder needs to restart before playback can continue."),
        .init(activeFailureIssue(.mediaServicesReset), .mediaServicesReset, "Playback Error", "The system media service restarted during playback."),
        .init(activeFailureIssue(.rendererFailed), .rendererFailed, "Playback Error", "The video renderer could not continue."),
        .init(.playbackControlFailed, .playbackControlFailed, "Playback Error", "The playback command could not be completed.", actions: [.confirm]),
        .init(.mediaFormatChangeFailed, .mediaFormatChangeFailed, "Unable to Change Format", "The video format could not be changed.", actions: [.confirm], locations: [.playerDeck]),
        .init(.audioTrackSelectionFailed, .audioTrackSelectionFailed, "Audio Error", "The audio track could not be changed.", actions: [.confirm], locations: [.playerDeck]),
        .init(.subtitleTrackSelectionFailed, .subtitleTrackSelectionFailed, "Subtitle Error", "The subtitle track could not be changed.", actions: [.confirm], locations: [.playerDeck]),
        .init(.presentationTransitionFailed, .presentationTransitionFailed, "Unable to Change Display", "The playback display could not be changed.", actions: [.confirm], locations: [.playerDeck]),
        .init(.presentationConversionFailed, .presentationConversionFailed, "Conversion Failed",
              "The playback display could not be changed. Enchron returned to the Media Library.", actions: [.confirm], locations: [.mediaLibrary]),
        .init(.surfaceAttachmentFailed, .surfaceAttachmentFailed, "Playback Error", "The video surface could not be attached."),
        .init(.environmentLoadingFailed, .environmentLoadingFailed, "Playback Error", "The selected environment could not be loaded.", locations: [.immersiveSpace]),
        .init(.capabilityUnavailable(.videoDecoderUnavailable), .capabilityUnavailable, "Unable to Play",
              "This device has no ProRes decoder, so this file cannot play.", strategy: .blockingCapabilityFact, actions: [.confirm], locations: [.playerDeck])
    ]

    #expect(expectations.map(\.category) == PlaybackUserVisibleIssueCategory.allCases)
    for e in expectations {
        let issue = e.issue
        #expect(issue.category == e.category && issue.title == e.title && issue.message == e.message)
        #expect(issue.messageStrategy == e.strategy && issue.allowedActions == e.actions && issue.presentationLocations == e.locations)
        #expect(Set(issue.allowedActions).count == issue.allowedActions.count && Set(issue.presentationLocations).count == issue.presentationLocations.count)
    }

    for cause in PlaybackActiveFailure.Cause.allCases {
        let issue = activeFailureIssue(cause)
        #expect(issue.category.rawValue == cause.rawValue && issue.allowedActions == [.retry, .close])
        #expect(issue.presentationLocations == [.mainWindow, .immersiveSpace] && issue.interruptsPlayback && issue.activePlaybackFailure?.cause == cause)
    }

    let cert = PlaybackUserVisibleIssue.serverCertificateChanged
    #expect(cert.category.rawValue == "server-certificate-changed" && cert.allowedActions == [.close])
    #expect(cert.presentationLocations == [.mainWindow, .immersiveSpace] && cert.interruptsPlayback && cert.activePlaybackFailure == nil)

    let arbitrary = PlaybackUserVisibleIssue.unsupportedVideoCodec(.init(codecName: "secret-server-diagnostic"))
    #expect(arbitrary.message == "This video uses a codec that Enchron does not support." && !arbitrary.message.contains("secret-server-diagnostic"))
    #expect(PlaybackUserVisibleIssue.unsupportedVideoCodec(.init(codecName: "mpeg4")).message == "This video uses MPEG-4 Part 2 video, which Enchron does not support.")
    #expect(PlaybackUnsupportedVideoCodec(codecName: "mpeg2video") == .mpeg2Video && PlaybackUnsupportedVideoCodec(codecName: "vc1") == .vc1)
}
