import CoreGraphics
@testable import Playback
import Testing

@MainActor
@Suite("Playback surface seek feedback")
struct PlaybackSurfaceSeekFeedbackTests {
    @Test("centered playhead, reachable ticks, and uppercase seconds readout")
    func seekFeedbackGeometryAndReadout() {
        typealias G = PlaybackSurfaceSeekFeedbackGeometry
        for x in [0.0, 18, -8, 30, -30, -6, 6] { #expect(G.position(offsetSeconds: x, selectedOffsetSeconds: x) == 160) }
        #expect(abs(G.position(offsetSeconds: 0, selectedOffsetSeconds: 18) - 73.6) < 0.0001)
        #expect(G.ticks(in: -6...30, interval: 5) == [-5, 0, 5, 10, 15, 20, 25, 30])
        #expect(G.ticks(in: -30...6, interval: 10) == [-30, -20, -10, 0])
        #expect(G.signedOffset(18) == "+18 S" && G.signedOffset(-8) == "−8 S" && G.signedOffset(0) == "+0 S")
    }
}
