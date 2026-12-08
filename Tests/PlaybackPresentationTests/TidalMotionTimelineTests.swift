import Testing
@testable import TidalEnvironment

struct TidalMotionTimelineTests {
    @Test func tidalMotionTimelineDissolveReverseAndSkyYaw() {
        var m = TidalMotionTimeline()
        m.request(.dark); #expect(m.sample.darkMix == 1 && m.sample.skyYaw == 0)
        m.request(.light); #expect(m.sample.darkMix == 0)
        m.advance(by: 0); m.request(.dark); #expect(m.sample.darkMix == 0)
        m.advance(by: 0.6)
        #expect(abs(m.sample.darkMix - 0.5) < 1e-5 && abs(m.sample.skyYaw - Float.pi / 2 - Float(0.6 * 2 * Double.pi / 7200)) < 1e-5)
        m.advance(by: 0.6)
        #expect(m.sample.darkMix == 1 && abs(m.sample.skyYaw - Float.pi - Float(1.2 * 2 * Double.pi / 7200)) < 1e-5)

        var r = TidalMotionTimeline(); r.advance(by: 0); r.request(.dark); r.advance(by: 0.3)
        let before = r.sample; r.request(.light)
        #expect(r.sample.darkMix == before.darkMix && r.sample.skyYaw == before.skyYaw)
        r.advance(by: 0.6); r.request(.light); r.advance(by: 0.600001)
        #expect(r.sample.darkMix == 0 && abs(r.sample.skyYaw - before.skyYaw - Float.pi - Float(1.200001 * 2 * Double.pi / 7200)) < 1e-5)

        var y = TidalMotionTimeline()
        y.advance(by: 1800); #expect(abs(y.sample.skyYaw - Float.pi / 2) < 1e-5)
        y.advance(by: 1800); #expect(abs(y.sample.skyYaw - Float.pi) < 1e-5)
        y.advance(by: 3600); #expect(y.sample.skyYaw == 0)
    }
}
