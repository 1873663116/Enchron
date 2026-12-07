import Foundation
import MediaSource
import Playback
import XCTest
@testable import Enchron

nonisolated final class ServerCertificateChangePlaybackBoundaryTests: XCTestCase {
    @MainActor
    func testCertificateChangePausesLocksIssueUntilStopAndSkipsPauseWhenIdle() {
        let change = ServerCertificateChange(address: "media.example:443", previousFingerprint: "AA:BB", currentFingerprint: "CC:DD")
        let failure = PlaybackActiveFailure(
            cause: .connectionInterrupted, causalPosition: .init(seconds: 20, duration: 120),
            runtimeGeneration: 9, requestID: URL(fileURLWithPath: "/tests/movie.mkv"), mediaSessionID: "session-9"
        )
        let genericIssue = PlaybackUserVisibleIssue.activePlaybackFailure(failure)
        let activeFailureObs = PlaybackRuntimeObservation(generation: failure.runtimeGeneration, event: .activeFailure(failure))

        var hasActive = true
        var isPlaying = true
        var pauseCount = 0
        var issue: PlaybackUserVisibleIssue?
        var diagnostics: [String] = []
        let boundary = ServerCertificateChangePlaybackBoundary(
            hasActivePlayback: { hasActive }, isPlaybackPlaying: { isPlaying },
            pausePlayback: { pauseCount += 1 }, setUserVisibleIssue: { issue = $0 }, recordDiagnostic: { diagnostics.append($0) }
        )

        boundary.receive(change)
        XCTAssertEqual(pauseCount, 1)
        XCTAssertEqual(issue, .serverCertificateChanged)
        XCTAssertEqual(diagnostics, ["certificateBoundary changed previous=AA:BB new=CC:DD"])

        issue = genericIssue
        boundary.receive(activeFailureObs)
        XCTAssertEqual(issue, .serverCertificateChanged)

        boundary.receive(PlaybackRuntimeObservation(generation: failure.runtimeGeneration, event: .stopped))
        issue = genericIssue
        boundary.receive(activeFailureObs)
        XCTAssertEqual(issue, genericIssue)

        hasActive = false
        isPlaying = false
        pauseCount = 0
        issue = nil
        boundary.receive(change)
        XCTAssertEqual(pauseCount, 0)
        XCTAssertEqual(issue, .serverCertificateChanged)
    }
}
