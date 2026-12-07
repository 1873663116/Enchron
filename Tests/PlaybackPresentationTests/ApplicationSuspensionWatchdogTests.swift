import Foundation
@testable import Playback
import Testing

@MainActor
@Suite("Application suspension detection")
struct ApplicationSuspensionWatchdogTests {
    @Test("gaps below threshold are jitter and gaps at or above report suspension")
    func suspensionDetectionThreshold() {
        #expect(!ApplicationSuspensionDetectionPolicy.detectedSuspension(gap: 0))
        #expect(!ApplicationSuspensionDetectionPolicy.detectedSuspension(gap: 9.9))
        #expect(ApplicationSuspensionDetectionPolicy.detectedSuspension(gap: 10))
        #expect(ApplicationSuspensionDetectionPolicy.detectedSuspension(gap: 300))
    }
}
